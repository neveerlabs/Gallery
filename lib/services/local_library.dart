import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:file_picker/file_picker.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../models/media_asset.dart';

class TrashMediaItem {
  const TrashMediaItem({required this.asset, required this.originalPath});

  final MediaAsset asset;
  final String originalPath;
}

class TrashEntry {
  const TrashEntry({
    required this.path,
    required this.infoPath,
    required this.originalPath,
    required this.isDirectory,
    required this.media,
  });

  final String path;
  final String infoPath;
  final String originalPath;
  final bool isDirectory;
  final List<TrashMediaItem> media;

  String get name => p.basename(originalPath);
  String get selectionKey => p.normalize(p.absolute(path));
  Iterable<String> get originalMediaPaths =>
      media.map((item) => item.originalPath);
}

class LocalLibrary {
  LocalLibrary({String? settingsPath, String? trashRoot})
    : _settingsFile = File(settingsPath ?? _settingsPath()),
      _trashRootOverride = trashRoot;

  final File _settingsFile;
  final String? _trashRootOverride;
  static const _maxItems = 20000;
  Future<void> _settingsWriteQueue = Future<void>.value();

  static String _settingsPath() {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      throw StateError('Cannot locate your home folder.');
    }
    final config = Platform.environment['XDG_CONFIG_HOME'];
    final configRoot = config == null || config.isEmpty
        ? p.join(home, '.config')
        : config;
    return p.join(configRoot, 'gallery', 'settings.json');
  }

  Future<Map<String, dynamic>> _readSettings() async {
    if (!await _settingsFile.exists()) return {};
    final content = await _settingsFile.readAsString();
    final decoded = jsonDecode(content);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Gallery settings file is invalid.');
    }
    return decoded;
  }

  Future<void> _writeSettings(Map<String, dynamic> settings) async {
    await _settingsFile.parent.create(recursive: true);
    await _settingsFile.writeAsString(jsonEncode(settings), flush: true);
    final result = await Process.run('chmod', ['600', _settingsFile.path]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        'Could not secure Gallery settings.',
        _settingsFile.path,
      );
    }
  }

  Future<void> _updateSettings(
    void Function(Map<String, dynamic>) update,
  ) async {
    final previousWrite = _settingsWriteQueue;
    final nextWrite = Completer<void>();
    _settingsWriteQueue = nextWrite.future;
    try {
      await previousWrite;
      final settings = await _readSettings();
      update(settings);
      await _writeSettings(settings);
    } finally {
      nextWrite.complete();
    }
  }

  Future<String?> readRoot() async =>
      (await _readSettings())['mediaRoot'] as String?;

  Future<List<String>> readApiKeys() async {
    final values = (await _readSettings())['geminiApiKeys'];
    if (values == null) return [];
    if (values is! List) {
      throw const FormatException('Gemini API key settings are invalid.');
    }
    return values.whereType<String>().toList(growable: true);
  }

  Future<List<String>> readFavoritePaths() async {
    final values = (await _readSettings())['favoriteMediaPaths'];
    if (values == null) return [];
    if (values is! List ||
        values.any((value) => value is! String || value.trim().isEmpty)) {
      throw const FormatException('Favorite media settings are invalid.');
    }
    return values
        .cast<String>()
        .map((path) => _normalizeFavoritePath(path))
        .toList(growable: false);
  }

  Future<void> saveRoot(String root) => _updateSettings((settings) {
    settings['mediaRoot'] = p.normalize(root);
  });

  Future<void> saveApiKeys(List<String> keys) => _updateSettings((settings) {
    settings['geminiApiKeys'] = keys;
  });

  Future<void> saveFavoritePaths(Iterable<String> paths) {
    final favorites = paths.map(_normalizeFavoritePath).toSet().toList()
      ..sort();
    return _updateSettings((settings) {
      settings['favoriteMediaPaths'] = favorites;
    });
  }

  String _normalizeFavoritePath(String path) {
    if (path.trim().isEmpty) {
      throw const FormatException('Favorite media paths cannot be empty.');
    }
    return p.normalize(p.absolute(path));
  }

  Future<Map<String, dynamic>> readSemanticIndex() async {
    final file = File(_semanticIndexPath());
    if (!await file.exists()) return {};
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Gallery semantic index is invalid.');
    }
    return decoded;
  }

  Future<void> saveSemanticIndex(Map<String, dynamic> index) async {
    final file = File(_semanticIndexPath());
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(index), flush: true);
  }

  Future<void> removeSemanticIndexEntries(Iterable<String> paths) async {
    final file = File(_semanticIndexPath());
    if (!await file.exists()) return;
    final index = await readSemanticIndex();
    var changed = false;
    for (final path in paths) {
      changed = index.remove(path) != null || changed;
    }
    if (changed) await saveSemanticIndex(index);
  }

  Future<bool> hasLockedPin() async {
    final settings = await _readSettings();
    return settings['lockedPinSalt'] is String &&
        settings['lockedPinHash'] is String;
  }

  Future<void> saveLockedPin(String pin) async {
    if (!RegExp(r'^\d{4,6}$').hasMatch(pin)) {
      throw ArgumentError.value(pin, 'pin', 'PIN must contain 4 to 6 digits.');
    }
    final random = Random.secure();
    final salt = List<int>.generate(
      16,
      (_) => random.nextInt(256),
    ).map((value) => value.toRadixString(16).padLeft(2, '0')).join();
    await _updateSettings((settings) {
      settings
        ..['lockedPinSalt'] = salt
        ..['lockedPinHash'] = sha256
            .convert(utf8.encode('$salt:$pin'))
            .toString();
    });
  }

  Future<bool> verifyLockedPin(String pin) async {
    if (!RegExp(r'^\d{4,6}$').hasMatch(pin)) return false;
    final settings = await _readSettings();
    final salt = settings['lockedPinSalt'];
    final expected = settings['lockedPinHash'];
    if (salt is! String || expected is! String) return false;
    final actualBytes = utf8.encode(
      sha256.convert(utf8.encode('$salt:$pin')).toString(),
    );
    final expectedBytes = utf8.encode(expected);
    if (actualBytes.length != expectedBytes.length) return false;
    var difference = 0;
    for (var index = 0; index < actualBytes.length; index++) {
      difference |= actualBytes[index] ^ expectedBytes[index];
    }
    return difference == 0;
  }

  Future<List<MediaAsset>> listLocked(
    String root, {
    required bool unlocked,
  }) async {
    if (!unlocked) {
      throw StateError('Unlock the Locked Folder before listing its media.');
    }
    final lockedDirectory = Directory(p.join(root, '.locked'));
    if (!await lockedDirectory.exists()) return const [];
    try {
      await _secureLockedDirectory(lockedDirectory.path);
    } on FileSystemException {
      if (await lockedDirectory.exists()) rethrow;
      return const [];
    }
    final assets = <MediaAsset>[];
    Future<void> visit(Directory directory) async {
      if (assets.length >= _maxItems) return;
      try {
        await for (final entity in directory.list(followLinks: false)) {
          if (assets.length >= _maxItems) break;
          final type = await FileSystemEntity.type(
            entity.path,
            followLinks: false,
          );
          if (type == FileSystemEntityType.directory && entity is Directory) {
            await visit(entity);
            continue;
          }
          if (type != FileSystemEntityType.file ||
              entity is! File ||
              MediaAsset.kindForPath(entity.path) == null) {
            continue;
          }
          try {
            assets.add(await MediaAsset.fromFile(entity, root: root));
          } on FileSystemException {
            if (await FileSystemEntity.type(entity.path, followLinks: false) ==
                FileSystemEntityType.file) {
              rethrow;
            }
          }
        }
      } on FileSystemException {
        if (await FileSystemEntity.type(directory.path, followLinks: false) ==
            FileSystemEntityType.directory) {
          rethrow;
        }
      }
    }

    await visit(lockedDirectory);
    assets.sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
    return assets;
  }

  Future<MediaAsset> moveToLocked(MediaAsset asset, String root) async {
    final source = File(asset.path);
    final sourcePath = p.normalize(p.absolute(source.path));
    final rootPath = p.normalize(p.absolute(root));
    final lockedPath = p.join(rootPath, '.locked');
    if (!p.isWithin(rootPath, sourcePath) ||
        p.isWithin(lockedPath, sourcePath) ||
        await FileSystemEntity.type(sourcePath, followLinks: false) !=
            FileSystemEntityType.file) {
      throw FileSystemException(
        'This media file cannot be moved into the Locked Folder.',
        asset.path,
      );
    }
    final destinationDirectory = Directory(lockedPath);
    await destinationDirectory.create(recursive: true);
    await _secureLockedDirectory(lockedPath);
    final destination = _uniquePath(lockedPath, p.basename(asset.path));
    final moved = await source.rename(destination);
    return MediaAsset.fromFile(moved, root: rootPath);
  }

  Future<MediaAsset> restoreFromLocked(MediaAsset asset, String root) async {
    final rootPath = p.normalize(p.absolute(root));
    return restoreFromLockedToFolder(asset, rootPath, rootPath);
  }

  Future<MediaAsset> restoreFromLockedToFolder(
    MediaAsset asset,
    String root,
    String destinationDirectory,
  ) async {
    final rootPath = p.normalize(p.absolute(root));
    final sourcePath = p.normalize(p.absolute(asset.path));
    final lockedPath = p.join(rootPath, '.locked');
    final destinationPath = p.normalize(p.absolute(destinationDirectory));
    await _secureLockedDirectory(lockedPath);
    if (!p.isWithin(lockedPath, sourcePath) ||
        await FileSystemEntity.type(sourcePath, followLinks: false) !=
            FileSystemEntityType.file) {
      throw FileSystemException(
        'This media file is not in the Locked Folder.',
        asset.path,
      );
    }
    if ((!p.equals(destinationPath, rootPath) &&
            !p.isWithin(rootPath, destinationPath)) ||
        p.equals(destinationPath, lockedPath) ||
        p.isWithin(lockedPath, destinationPath) ||
        !await _isLibraryDirectory(rootPath, destinationPath)) {
      throw FileSystemException(
        'The restore destination must be a visible library folder.',
        destinationPath,
      );
    }
    if (!p.equals(destinationPath, rootPath) &&
        p
            .split(p.relative(destinationPath, from: rootPath))
            .any((part) => part.startsWith('.'))) {
      throw FileSystemException(
        'The restore destination must be a visible library folder.',
        destinationPath,
      );
    }
    final destination = _uniquePath(destinationPath, p.basename(asset.path));
    final restored = await File(sourcePath).rename(destination);
    return MediaAsset.fromFile(restored, root: rootPath);
  }

  Future<void> deleteEmptyFolder(String root, String folderPath) async {
    final rootPath = p.normalize(p.absolute(root));
    final sourcePath = p.normalize(p.absolute(folderPath));
    if (!await _isManagedVisibleFolder(rootPath, sourcePath)) {
      throw FileSystemException(
        'The selected folder cannot be removed.',
        sourcePath,
      );
    }
    final directory = Directory(sourcePath);
    await for (final _ in directory.list(followLinks: false)) {
      throw FileSystemException('The folder is no longer empty.', sourcePath);
    }
    await directory.delete();
  }

  Future<void> _secureLockedDirectory(String path) async {
    final initialType = await FileSystemEntity.type(path, followLinks: false);
    if (initialType == FileSystemEntityType.notFound) {
      await Directory(path).create();
    } else if (initialType != FileSystemEntityType.directory) {
      throw FileSystemException(
        'The Locked Folder path is not a real directory.',
        path,
      );
    }
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException(
        'The Locked Folder path is not a real directory.',
        path,
      );
    }
    final result = await Process.run('chmod', ['700', path]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        'Could not secure the Locked Folder directory.',
        path,
      );
    }
  }

  static String _semanticIndexPath() {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      throw StateError('Cannot locate your home folder.');
    }
    final cache = Platform.environment['XDG_CACHE_HOME'];
    final cacheRoot = cache == null || cache.isEmpty
        ? p.join(home, '.cache')
        : cache;
    return p.join(cacheRoot, 'gallery', 'semantic-index.json');
  }

  Future<String?> chooseRoot() async {
    final selected = await FilePicker.pickDirectory(
      dialogTitle: 'Choose your Gallery media folder',
    );
    return selected?.toFilePath();
  }

  Future<List<MediaAsset>> scan(String root) async {
    final directory = Directory(root);
    if (!await directory.exists()) {
      throw FileSystemException(
        'The selected media folder no longer exists.',
        root,
      );
    }
    final assets = <MediaAsset>[];
    Future<void> visit(Directory current) async {
      if (assets.length >= _maxItems) return;
      try {
        await for (final entity in current.list(followLinks: false)) {
          if (assets.length >= _maxItems) break;
          if (p.basename(entity.path).startsWith('.')) continue;
          final type = await FileSystemEntity.type(
            entity.path,
            followLinks: false,
          );
          if (type == FileSystemEntityType.directory && entity is Directory) {
            await visit(entity);
            continue;
          }
          if (type != FileSystemEntityType.file || entity is! File) continue;
          if (MediaAsset.kindForPath(entity.path) == null) continue;
          try {
            assets.add(await MediaAsset.fromFile(entity, root: root));
          } on FileSystemException {
            if (await FileSystemEntity.type(entity.path, followLinks: false) ==
                FileSystemEntityType.file) {
              rethrow;
            }
          }
        }
      } on FileSystemException {
        if (await FileSystemEntity.type(current.path, followLinks: false) ==
            FileSystemEntityType.directory) {
          rethrow;
        }
      }
    }

    await visit(directory);
    assets.sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
    return assets;
  }

  Future<List<String>> listFolders(String root) async {
    final rootPath = p.normalize(p.absolute(root));
    final rootDirectory = Directory(rootPath);
    if (!await rootDirectory.exists()) {
      throw FileSystemException(
        'The selected media folder no longer exists.',
        rootPath,
      );
    }
    final folders = <String>{'Root folder'};
    Future<void> visit(Directory current) async {
      try {
        await for (final entity in current.list(followLinks: false)) {
          if (p.basename(entity.path).startsWith('.')) continue;
          if (entity is! Directory ||
              await FileSystemEntity.type(entity.path, followLinks: false) !=
                  FileSystemEntityType.directory) {
            continue;
          }
          folders.add(p.relative(entity.path, from: rootPath));
          await visit(entity);
        }
      } on FileSystemException {
        if (await FileSystemEntity.type(current.path, followLinks: false) ==
            FileSystemEntityType.directory) {
          rethrow;
        }
      }
    }

    await visit(rootDirectory);
    final nestedFolders =
        folders.where((folder) => folder != 'Root folder').toList()..sort();
    return ['Root folder', ...nestedFolders];
  }

  static String? validateFolderName(String folderName) {
    final name = folderName.trim();
    if (name.isEmpty) return 'Enter a folder name';
    if (name == '.' || name == '..') return 'Choose a different folder name';
    if (name.startsWith('.')) return 'Folder names cannot start with a dot';
    if (name.contains('/') || name.contains(r'\')) {
      return 'Folder names cannot contain path separators';
    }
    if (name.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      return 'Folder names cannot contain control characters';
    }
    return null;
  }

  Future<String> createFolder(
    String root,
    String folderName, {
    String? parentPath,
  }) async {
    final validationError = validateFolderName(folderName);
    if (validationError != null) throw FormatException(validationError);
    final rootPath = p.normalize(p.absolute(root));
    final destinationDirectory = p.normalize(
      p.absolute(parentPath ?? rootPath),
    );
    final lockedPath = p.join(rootPath, '.locked');
    if ((!p.equals(destinationDirectory, rootPath) &&
            !p.isWithin(rootPath, destinationDirectory)) ||
        p.equals(destinationDirectory, lockedPath) ||
        p.isWithin(lockedPath, destinationDirectory)) {
      throw FileSystemException(
        'Folders can only be created in the selected library.',
        destinationDirectory,
      );
    }
    if (!await _isLibraryDirectory(rootPath, destinationDirectory)) {
      throw FileSystemException(
        'The destination folder no longer exists.',
        destinationDirectory,
      );
    }
    final destination = p.join(destinationDirectory, folderName.trim());
    if (await FileSystemEntity.type(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException(
        'A file or folder with that name already exists.',
        destination,
      );
    }
    await Directory(destination).create();
    return destination;
  }

  Future<String> renameFolder(
    String root,
    String folderPath,
    String requestedName,
  ) async {
    final validationError = validateFolderName(requestedName);
    if (validationError != null) throw FormatException(validationError);
    final rootPath = p.normalize(p.absolute(root));
    final sourcePath = p.normalize(p.absolute(folderPath));
    if (!await _isManagedVisibleFolder(rootPath, sourcePath)) {
      throw FileSystemException(
        'The selected folder cannot be renamed.',
        sourcePath,
      );
    }
    final destination = p.join(p.dirname(sourcePath), requestedName.trim());
    if (await FileSystemEntity.type(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException(
        'A file or folder with that name already exists.',
        destination,
      );
    }
    final renamed = await Directory(sourcePath).rename(destination);
    return p.normalize(p.absolute(renamed.path));
  }

  Future<void> deleteFolder(String root, String folderPath) async {
    final rootPath = p.normalize(p.absolute(root));
    final sourcePath = p.normalize(p.absolute(folderPath));
    if (!await _isManagedVisibleFolder(rootPath, sourcePath)) {
      throw FileSystemException(
        'The selected folder cannot be deleted.',
        sourcePath,
      );
    }
    await Directory(sourcePath).delete(recursive: true);
  }

  Stream<FileSystemEvent> watchRoot(String root) {
    final rootPath = p.normalize(p.absolute(root));
    return _watchDirectoryTree(
      Directory(rootPath),
      shouldWatchPath: (path) {
        if (p.equals(path, rootPath)) return true;
        if (!p.isWithin(rootPath, path)) return false;
        final relativePath = p.relative(path, from: rootPath);
        return !p.split(relativePath).any((part) => part.startsWith('.'));
      },
    );
  }

  Future<Stream<FileSystemEvent>> watchLocked(String root) async {
    final rootPath = p.normalize(p.absolute(root));
    final lockedDirectory = Directory(p.join(rootPath, '.locked'));
    await lockedDirectory.create(recursive: true);
    await _secureLockedDirectory(lockedDirectory.path);
    return _watchLockedDirectory(rootPath, lockedDirectory.path);
  }

  Stream<FileSystemEvent> _watchDirectoryTree(
    Directory root, {
    required bool Function(String path) shouldWatchPath,
  }) {
    final subscriptions = <String, StreamSubscription<FileSystemEvent>>{};
    final attaching = <String, Future<void>>{};
    var stopped = false;
    late final StreamController<FileSystemEvent> controller;
    late Future<void> Function(Directory directory) attachDirectory;
    late Future<void> Function(String path) replaceDirectory;
    late Future<void> Function(String path) synchronizeDirectory;

    void reportError(Object error, StackTrace stackTrace) {
      if (!stopped && !controller.isClosed) {
        controller.addError(error, stackTrace);
      }
    }

    Future<void> detachSubtree(String path) async {
      final paths = subscriptions.keys
          .where(
            (candidate) =>
                p.equals(candidate, path) || p.isWithin(path, candidate),
          )
          .toList(growable: false);
      for (final watchedPath in paths) {
        final subscription = subscriptions.remove(watchedPath);
        if (subscription != null) await subscription.cancel();
      }
    }

    Future<void> attachDirectoryContents(String path) async {
      try {
        final subscription = Directory(path)
            .watch(recursive: false)
            .listen(
              (event) {
                final changedPath = p.normalize(p.absolute(event.path));
                if (stopped || !shouldWatchPath(changedPath)) return;
                if (!controller.isClosed) controller.add(event);
                if (event.isDirectory) {
                  final addedOrMoved =
                      (event.type &
                          (FileSystemEvent.create | FileSystemEvent.move)) !=
                      0;
                  if (addedOrMoved) {
                    unawaited(replaceDirectory(changedPath));
                  } else if ((event.type & FileSystemEvent.delete) != 0) {
                    unawaited(synchronizeDirectory(changedPath));
                  }
                }
              },
              onError: (Object error, StackTrace stackTrace) {
                if (!stopped && !controller.isClosed) {
                  controller.addError(error, stackTrace);
                }
              },
            );
        subscriptions[path] = subscription;

        try {
          await for (final entity in Directory(path).list(followLinks: false)) {
            if (stopped) break;
            if (entity is Directory) {
              await attachDirectory(entity);
            }
          }
        } on FileSystemException catch (error, stackTrace) {
          if (!stopped &&
              await FileSystemEntity.type(path, followLinks: false) ==
                  FileSystemEntityType.directory) {
            reportError(error, stackTrace);
          }
        }
      } on FileSystemException catch (error, stackTrace) {
        if (!stopped &&
            await FileSystemEntity.type(path, followLinks: false) ==
                FileSystemEntityType.directory) {
          reportError(error, stackTrace);
        }
      } catch (error, stackTrace) {
        reportError(error, stackTrace);
      }
    }

    attachDirectory = (directory) {
      final path = p.normalize(p.absolute(directory.path));
      if (stopped ||
          !shouldWatchPath(path) ||
          subscriptions.containsKey(path)) {
        return Future<void>.value();
      }
      final pending = attaching[path];
      if (pending != null) return pending;
      final completer = Completer<void>();
      attaching[path] = completer.future;
      unawaited(() async {
        try {
          await attachDirectoryContents(path);
        } finally {
          if (identical(attaching[path], completer.future)) {
            attaching.remove(path);
          }
          completer.complete();
        }
      }());
      return completer.future;
    };

    replaceDirectory = (path) async {
      try {
        if (!subscriptions.containsKey(path) && attaching[path] == null) {
          await attachDirectory(Directory(path));
          return;
        }
        final pending = attaching.entries
            .where(
              (entry) =>
                  p.equals(entry.key, path) || p.isWithin(path, entry.key),
            )
            .map((entry) => entry.value)
            .toList(growable: false);
        if (pending.isNotEmpty) await Future.wait(pending);
        await detachSubtree(path);
        if (stopped ||
            await FileSystemEntity.type(path, followLinks: false) !=
                FileSystemEntityType.directory) {
          return;
        }
        await attachDirectory(Directory(path));
      } catch (error, stackTrace) {
        reportError(error, stackTrace);
      }
    };

    synchronizeDirectory = (path) async {
      try {
        final type = await FileSystemEntity.type(path, followLinks: false);
        if (type == FileSystemEntityType.directory) {
          await replaceDirectory(path);
          return;
        }
        await detachSubtree(path);
        if (await FileSystemEntity.type(path, followLinks: false) ==
            FileSystemEntityType.directory) {
          await replaceDirectory(path);
        }
      } catch (error, stackTrace) {
        reportError(error, stackTrace);
      }
    };

    controller = StreamController<FileSystemEvent>(
      onListen: () => unawaited(attachDirectory(root)),
      onCancel: () async {
        stopped = true;
        final activeSubscriptions = subscriptions.values.toList(
          growable: false,
        );
        subscriptions.clear();
        await Future.wait(
          activeSubscriptions.map((subscription) {
            return subscription.cancel();
          }),
        );
      },
    );
    return controller.stream;
  }

  Stream<FileSystemEvent> _watchLockedDirectory(
    String rootPath,
    String lockedPath,
  ) {
    StreamSubscription<FileSystemEvent>? rootSubscription;
    StreamSubscription<FileSystemEvent>? lockedSubscription;
    var stopped = false;
    var generation = 0;
    late final StreamController<FileSystemEvent> controller;

    void listenLockedTree() {
      lockedSubscription =
          _watchDirectoryTree(
            Directory(lockedPath),
            shouldWatchPath: (path) =>
                p.equals(path, lockedPath) || p.isWithin(lockedPath, path),
          ).listen(
            (event) {
              if (!stopped && !controller.isClosed) controller.add(event);
            },
            onError: (Object error, StackTrace stackTrace) {
              if (!stopped && !controller.isClosed) {
                controller.addError(error, stackTrace);
              }
            },
          );
    }

    Future<void> refreshLockedWatcher() async {
      final currentGeneration = ++generation;
      final previousSubscription = lockedSubscription;
      lockedSubscription = null;
      try {
        await previousSubscription?.cancel();
        if (stopped || currentGeneration != generation) return;
        if (await FileSystemEntity.type(lockedPath, followLinks: false) !=
            FileSystemEntityType.directory) {
          return;
        }
        await _secureLockedDirectory(lockedPath);
        if (stopped || currentGeneration != generation) return;
        listenLockedTree();
      } catch (error, stackTrace) {
        if (!stopped && !controller.isClosed) {
          controller.addError(error, stackTrace);
        }
      }
    }

    controller = StreamController<FileSystemEvent>(
      onListen: () {
        try {
          rootSubscription = Directory(rootPath)
              .watch(recursive: false)
              .listen(
                (event) {
                  final changedPath = p.normalize(p.absolute(event.path));
                  final boundaryChange =
                      event.type &
                      (FileSystemEvent.create |
                          FileSystemEvent.delete |
                          FileSystemEvent.move);
                  if (!event.isDirectory ||
                      boundaryChange == 0 ||
                      !p.equals(changedPath, lockedPath)) {
                    return;
                  }
                  if (!stopped && !controller.isClosed) controller.add(event);
                  unawaited(refreshLockedWatcher());
                },
                onError: (Object error, StackTrace stackTrace) {
                  if (!stopped && !controller.isClosed) {
                    controller.addError(error, stackTrace);
                  }
                },
              );
          listenLockedTree();
        } catch (error, stackTrace) {
          controller.addError(error, stackTrace);
        }
      },
      onCancel: () async {
        stopped = true;
        generation++;
        await rootSubscription?.cancel();
        await lockedSubscription?.cancel();
      },
    );
    return controller.stream;
  }

  Future<List<MediaAsset>> importFiles(String root, List<String> paths) async {
    final imported = <MediaAsset>[];
    for (final sourcePath in paths) {
      final source = File(sourcePath);
      if (MediaAsset.kindForPath(sourcePath) == null ||
          !await source.exists()) {
        throw FileSystemException(
          'This file is not a supported photo or video.',
          sourcePath,
        );
      }
      if (p.isWithin(root, p.absolute(sourcePath)) ||
          p.equals(root, p.absolute(sourcePath))) {
        continue;
      }
      final destination = _uniquePath(root, p.basename(sourcePath));
      await source.copy(destination);
      imported.add(await MediaAsset.fromFile(File(destination), root: root));
    }
    return imported;
  }

  Future<List<MediaAsset>> importFilesToLocked(
    String root,
    List<String> paths,
  ) async {
    final rootPath = p.normalize(p.absolute(root));
    final lockedPath = p.join(rootPath, '.locked');
    final lockedDirectory = Directory(lockedPath);
    await lockedDirectory.create(recursive: true);
    await _secureLockedDirectory(lockedPath);

    final imported = <MediaAsset>[];
    for (final sourcePath in paths) {
      final source = File(sourcePath);
      final normalizedSourcePath = p.normalize(p.absolute(sourcePath));
      if (MediaAsset.kindForPath(sourcePath) == null ||
          await FileSystemEntity.type(sourcePath, followLinks: false) !=
              FileSystemEntityType.file) {
        throw FileSystemException(
          'This file is not a supported photo or video.',
          sourcePath,
        );
      }
      if (p.isWithin(rootPath, normalizedSourcePath) ||
          p.equals(rootPath, normalizedSourcePath)) {
        throw FileSystemException(
          'Library files must be moved with the Locked Folder action.',
          sourcePath,
        );
      }
      final destination = _uniquePath(lockedPath, p.basename(sourcePath));
      final copied = await source.copy(destination);
      imported.add(await MediaAsset.fromFile(copied, root: rootPath));
    }
    return imported;
  }

  Future<MediaAsset> rename(
    MediaAsset asset,
    String requestedName,
    String root,
  ) async {
    final safeName = normalizedMediaName(asset.name, requestedName);
    final destination = p.join(p.dirname(asset.path), safeName);
    if (p.equals(destination, asset.path)) return asset;
    if (await File(destination).exists()) {
      throw FileSystemException(
        'A file with that name already exists.',
        destination,
      );
    }
    final renamed = await File(asset.path).rename(destination);
    return MediaAsset.fromFile(renamed, root: root);
  }

  Future<MediaAsset> moveToFolder(
    MediaAsset asset,
    String root,
    String destinationDirectory,
  ) async {
    final rootPath = p.normalize(p.absolute(root));
    final sourcePath = p.normalize(p.absolute(asset.path));
    final destinationPath = p.normalize(p.absolute(destinationDirectory));
    final lockedPath = p.join(rootPath, '.locked');
    if (!p.isWithin(rootPath, sourcePath) ||
        p.equals(sourcePath, lockedPath) ||
        p.isWithin(lockedPath, sourcePath)) {
      throw FileSystemException(
        'Only files in the main library can be moved to another folder.',
        sourcePath,
      );
    }
    if ((!p.equals(destinationPath, rootPath) &&
            !p.isWithin(rootPath, destinationPath)) ||
        p.equals(destinationPath, lockedPath) ||
        p.isWithin(lockedPath, destinationPath)) {
      throw FileSystemException(
        'The destination must be a folder in the main library.',
        destinationPath,
      );
    }
    if (await FileSystemEntity.type(sourcePath, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException(
        'The media file no longer exists or is not a regular file.',
        sourcePath,
      );
    }
    if (!await _isLibraryDirectory(rootPath, destinationPath)) {
      throw FileSystemException(
        'The destination folder no longer exists.',
        destinationPath,
      );
    }
    if (p.equals(p.dirname(sourcePath), destinationPath)) return asset;

    final destination = await _reserveUniqueFilePath(
      destinationPath,
      p.basename(sourcePath),
    );
    final source = File(sourcePath);
    try {
      final moved = await source.rename(destination);
      return await MediaAsset.fromFile(moved, root: rootPath);
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != 18) {
        await File(destination).delete();
        rethrow;
      }
      try {
        await source.copy(destination);
        await source.delete();
      } catch (moveError, stackTrace) {
        try {
          if (await File(destination).exists()) {
            await File(destination).delete();
          }
        } catch (cleanupError) {
          throw FileSystemException(
            'The move failed and its incomplete destination could not be removed: $cleanupError',
            destination,
          );
        }
        Error.throwWithStackTrace(moveError, stackTrace);
      }
      return MediaAsset.fromFile(File(destination), root: rootPath);
    }
  }

  Future<MediaAsset> renameFromAi(
    MediaAsset asset,
    String suggestedStem,
    String root,
  ) async {
    final stem = p
        .basenameWithoutExtension(suggestedStem.trim())
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'-+'), '-')
        .replaceAll(RegExp(r'^-|-$'), '');
    if (stem.isEmpty) {
      throw const FormatException('AI did not suggest a usable filename.');
    }
    final requestedName = normalizedMediaName(
      asset.name,
      stem.substring(0, stem.length > 90 ? 90 : stem.length),
    );
    if (requestedName == asset.name) return asset;
    final destination = _uniquePath(p.dirname(asset.path), requestedName);
    final renamed = await File(asset.path).rename(destination);
    return MediaAsset.fromFile(renamed, root: root);
  }

  Future<void> moveToTrash(MediaAsset asset) async {
    if (await FileSystemEntity.type(asset.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException(
        'The media file no longer exists or is not a regular file.',
        asset.path,
      );
    }

    try {
      final result = await Process.run('gio', ['trash', asset.path]);
      if (result.exitCode == 0) return;
    } on ProcessException {
      // Use the freedesktop Trash directory when gio is unavailable.
    }

    await _moveToTrashFallback(asset.path);
  }

  Future<void> moveFolderToTrash(String root, String folderPath) async {
    final rootPath = p.normalize(p.absolute(root));
    final sourcePath = p.normalize(p.absolute(folderPath));
    if (!await _isManagedVisibleFolder(rootPath, sourcePath)) {
      throw FileSystemException(
        'The selected folder cannot be moved to Trash.',
        sourcePath,
      );
    }
    try {
      final result = await Process.run('gio', ['trash', sourcePath]);
      if (result.exitCode == 0) return;
    } on ProcessException {
      // Use the freedesktop Trash directory when gio is unavailable.
    }
    await _moveToTrashFallback(sourcePath);
  }

  Future<List<TrashEntry>> listTrash(
    String root, {
    bool includeLocked = false,
  }) async {
    final rootPath = p.normalize(p.absolute(root));
    final filesDirectory = Directory(p.join(_trashRootPath, 'files'));
    final infoDirectory = Directory(p.join(_trashRootPath, 'info'));
    if (!await filesDirectory.exists() || !await infoDirectory.exists()) {
      return const [];
    }
    final entries = <TrashEntry>[];
    await for (final entity in filesDirectory.list(followLinks: false)) {
      if (entries.length >= _maxItems) break;
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type != FileSystemEntityType.file &&
          type != FileSystemEntityType.directory) {
        continue;
      }
      final infoPath = p.join(
        infoDirectory.path,
        '${p.basename(entity.path)}.trashinfo',
      );
      final infoFile = File(infoPath);
      if (!await infoFile.exists()) continue;
      final originalPath = _readTrashInfoPath(await infoFile.readAsString());
      final isLockedMedia =
          includeLocked &&
          type == FileSystemEntityType.file &&
          _isLockedMediaPath(rootPath, originalPath);
      if (!_isVisibleLibraryPath(rootPath, originalPath) && !isLockedMedia) {
        continue;
      }
      final media = <TrashMediaItem>[];
      if (type == FileSystemEntityType.file) {
        if (MediaAsset.kindForPath(originalPath) == null) continue;
        media.add(
          await _trashMediaItem(File(entity.path), originalPath, rootPath),
        );
      } else {
        await _collectTrashFolderMedia(
          Directory(entity.path),
          originalPath,
          rootPath,
          media,
          '',
        );
      }
      entries.add(
        TrashEntry(
          path: p.normalize(p.absolute(entity.path)),
          infoPath: infoPath,
          originalPath: originalPath,
          isDirectory: type == FileSystemEntityType.directory,
          media: List.unmodifiable(media),
        ),
      );
    }
    entries.sort(
      (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );
    return entries;
  }

  Future<void> deleteTrashEntry(TrashEntry entry, String root) async {
    await _validateTrashEntry(entry, root);
    await _deleteEntity(entry.path);
    final metadata = File(entry.infoPath);
    if (await metadata.exists()) await metadata.delete();
  }

  Future<String> restoreTrashEntry(
    TrashEntry entry,
    String root, {
    bool allowLocked = false,
  }) async {
    await _validateTrashEntry(entry, root, allowLocked: allowLocked);
    final originalPath = entry.originalPath;
    final parentPath = p.dirname(originalPath);
    await _ensureVisibleRestoreParent(
      root,
      parentPath,
      allowLocked: allowLocked,
    );
    final destination = _uniquePath(parentPath, p.basename(originalPath));
    await _moveEntity(entry.path, destination);
    final metadata = File(entry.infoPath);
    if (await metadata.exists()) await metadata.delete();
    return destination;
  }

  String get _trashRootPath {
    final override = _trashRootOverride;
    if (override != null) return p.normalize(p.absolute(override));
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      throw StateError('Cannot locate your home folder for the desktop Trash.');
    }
    final dataHome = Platform.environment['XDG_DATA_HOME'];
    final dataRoot = dataHome == null || dataHome.isEmpty
        ? p.join(home, '.local', 'share')
        : dataHome;
    return p.join(dataRoot, 'Trash');
  }

  Future<void> _moveToTrashFallback(String sourcePath) async {
    final filesDirectory = Directory(p.join(_trashRootPath, 'files'));
    final infoDirectory = Directory(p.join(_trashRootPath, 'info'));
    await filesDirectory.create(recursive: true);
    await infoDirectory.create(recursive: true);
    final destinationPath = _uniquePath(
      filesDirectory.path,
      p.basename(sourcePath),
    );
    final infoFile = File(
      p.join(infoDirectory.path, '${p.basename(destinationPath)}.trashinfo'),
    );
    final deletion = DateTime.now();
    final deletionDate =
        '${deletion.year.toString().padLeft(4, '0')}-'
        '${deletion.month.toString().padLeft(2, '0')}-'
        '${deletion.day.toString().padLeft(2, '0')}T'
        '${deletion.hour.toString().padLeft(2, '0')}:'
        '${deletion.minute.toString().padLeft(2, '0')}:'
        '${deletion.second.toString().padLeft(2, '0')}';
    final encodedPath = Uri.encodeComponent(p.absolute(sourcePath))
        .replaceAll('%2F', '/');
    await infoFile.writeAsString(
      '[Trash Info]\nPath=$encodedPath\nDeletionDate=$deletionDate\n',
      flush: true,
    );
    try {
      await _moveEntity(sourcePath, destinationPath);
    } catch (_) {
      if (await infoFile.exists()) await infoFile.delete();
      rethrow;
    }
  }

  String _readTrashInfoPath(String content) {
    String? encodedPath;
    for (final line in const LineSplitter().convert(content)) {
      if (line.startsWith('Path=')) {
        encodedPath = line.substring('Path='.length);
        break;
      }
    }
    if (encodedPath == null || encodedPath.isEmpty) {
      throw const FormatException('Trash metadata has no original path.');
    }
    final originalPath = Uri.decodeComponent(encodedPath);
    if (!p.isAbsolute(originalPath)) {
      throw const FormatException('Trash metadata path must be absolute.');
    }
    return p.normalize(p.absolute(originalPath));
  }

  bool _isVisibleLibraryPath(String root, String path) {
    if (!p.isWithin(root, path)) return false;
    final relative = p.relative(path, from: root);
    return !p.split(relative).any((part) => part.startsWith('.'));
  }

  bool _isLockedMediaPath(String root, String path) {
    final lockedPath = p.join(root, '.locked');
    return p.isWithin(lockedPath, path);
  }

  Future<void> _collectTrashFolderMedia(
    Directory directory,
    String originalFolderPath,
    String root,
    List<TrashMediaItem> media,
    String relativeDirectory,
  ) async {
    if (media.length >= _maxItems) return;
    await for (final entity in directory.list(followLinks: false)) {
      if (media.length >= _maxItems) break;
      if (p.basename(entity.path).startsWith('.')) continue;
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type == FileSystemEntityType.directory && entity is Directory) {
        await _collectTrashFolderMedia(
          entity,
          originalFolderPath,
          root,
          media,
          p.join(relativeDirectory, p.basename(entity.path)),
        );
        continue;
      }
      if (type != FileSystemEntityType.file ||
          entity is! File ||
          MediaAsset.kindForPath(entity.path) == null) {
        continue;
      }
      final originalPath = p.normalize(
        p.join(originalFolderPath, relativeDirectory, p.basename(entity.path)),
      );
      media.add(await _trashMediaItem(entity, originalPath, root));
    }
  }

  Future<TrashMediaItem> _trashMediaItem(
    File file,
    String originalPath,
    String root,
  ) async {
    final physical = await MediaAsset.fromFile(file, root: root);
    final generated =
        p.isWithin(p.join(root, 'generate'), originalPath) ||
        p.isWithin(p.join(root, 'Generated'), originalPath);
    final asset = MediaAsset(
      path: physical.path,
      name: p.basename(originalPath),
      kind: generated
          ? MediaKind.generated
          : MediaAsset.kindForPath(originalPath)!,
      size: physical.size,
      modifiedAt: physical.modifiedAt,
    );
    return TrashMediaItem(asset: asset, originalPath: originalPath);
  }

  Future<void> _validateTrashEntry(
    TrashEntry entry,
    String root, {
    bool allowLocked = false,
  }) async {
    final rootPath = p.normalize(p.absolute(root));
    final filesPath = p.normalize(p.join(_trashRootPath, 'files'));
    final infoPath = p.normalize(p.join(_trashRootPath, 'info'));
    final expectedInfoPath = p.join(
      infoPath,
      '${p.basename(entry.path)}.trashinfo',
    );
    final lockedMedia =
        allowLocked &&
        !entry.isDirectory &&
        _isLockedMediaPath(rootPath, entry.originalPath);
    if (!p.isWithin(filesPath, entry.path) ||
        !p.equals(expectedInfoPath, entry.infoPath) ||
        (!_isVisibleLibraryPath(rootPath, entry.originalPath) &&
            !lockedMedia)) {
      throw FileSystemException('This Trash entry is not a library item.');
    }
    final expectedType = entry.isDirectory
        ? FileSystemEntityType.directory
        : FileSystemEntityType.file;
    if (await FileSystemEntity.type(entry.path, followLinks: false) !=
        expectedType) {
      throw FileSystemException(
        'This Trash item no longer exists.',
        entry.path,
      );
    }
    if (!await File(entry.infoPath).exists()) {
      throw FileSystemException('Trash metadata is missing.', entry.infoPath);
    }
    if (_readTrashInfoPath(await File(entry.infoPath).readAsString()) !=
        entry.originalPath) {
      throw FileSystemException(
        'Trash metadata changed; refresh Trash and try again.',
        entry.infoPath,
      );
    }
  }

  Future<void> _ensureVisibleRestoreParent(
    String root,
    String parent, {
    bool allowLocked = false,
  }) async {
    final rootPath = p.normalize(p.absolute(root));
    final parentPath = p.normalize(p.absolute(parent));
    final lockedPath = p.join(rootPath, '.locked');
    if (allowLocked && p.equals(lockedPath, parentPath)) {
      await _secureLockedDirectory(lockedPath);
      return;
    }
    if (!p.equals(rootPath, parentPath) &&
        (!p.isWithin(rootPath, parentPath) ||
            !_isVisibleLibraryPath(rootPath, parentPath))) {
      throw FileSystemException(
        'The original location is not a visible library folder.',
        parentPath,
      );
    }
    if (p.equals(rootPath, parentPath)) return;
    var current = rootPath;
    for (final part in p.split(p.relative(parentPath, from: rootPath))) {
      current = p.join(current, part);
      final type = await FileSystemEntity.type(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        await Directory(current).create();
      } else if (type != FileSystemEntityType.directory) {
        throw FileSystemException(
          'The original location is blocked by a non-folder item.',
          current,
        );
      }
    }
  }

  Future<void> _moveEntity(String sourcePath, String destinationPath) async {
    final type = await FileSystemEntity.type(sourcePath, followLinks: false);
    try {
      if (type == FileSystemEntityType.file) {
        await File(sourcePath).rename(destinationPath);
      } else if (type == FileSystemEntityType.directory) {
        await Directory(sourcePath).rename(destinationPath);
      } else {
        throw FileSystemException('Unsupported Trash item type.', sourcePath);
      }
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != 18) rethrow;
      try {
        await _copyEntity(sourcePath, destinationPath);
        await _deleteEntity(sourcePath);
      } catch (copyError, stackTrace) {
        try {
          if (await FileSystemEntity.type(
                destinationPath,
                followLinks: false,
              ) !=
              FileSystemEntityType.notFound) {
            await _deleteEntity(destinationPath);
          }
        } catch (cleanupError) {
          throw FileSystemException(
            'The move failed and its incomplete destination could not be removed: $cleanupError',
            destinationPath,
          );
        }
        Error.throwWithStackTrace(copyError, stackTrace);
      }
    }
  }

  Future<void> _copyEntity(String sourcePath, String destinationPath) async {
    final type = await FileSystemEntity.type(sourcePath, followLinks: false);
    if (type == FileSystemEntityType.file) {
      await File(sourcePath).copy(destinationPath);
      return;
    }
    if (type == FileSystemEntityType.link) {
      final target = await Link(sourcePath).target();
      await Link(destinationPath).create(target);
      return;
    }
    if (type != FileSystemEntityType.directory) {
      throw FileSystemException('Unsupported file type.', sourcePath);
    }
    final destination = Directory(destinationPath);
    await destination.create();
    await for (final entity in Directory(sourcePath).list(followLinks: false)) {
      await _copyEntity(
        entity.path,
        p.join(destinationPath, p.basename(entity.path)),
      );
    }
  }

  Future<void> _deleteEntity(String path) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.file) {
      await File(path).delete();
    } else if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else if (type == FileSystemEntityType.link) {
      await Link(path).delete();
    } else if (type == FileSystemEntityType.notFound) {
      throw FileSystemException('Trash item no longer exists.', path);
    } else {
      throw FileSystemException('Unsupported Trash item type.', path);
    }
  }

  Future<List<String>> videoAnalysisFrames(MediaAsset asset) async {
    if (asset.kind != MediaKind.video) return const [];
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      throw StateError('Cannot locate your home folder for video analysis.');
    }
    final cache = Platform.environment['XDG_CACHE_HOME'];
    final cacheRoot = cache == null || cache.isEmpty
        ? p.join(home, '.cache')
        : cache;
    final sourceStamp =
        '${asset.path}:${asset.modifiedAt.microsecondsSinceEpoch}:${asset.size}';
    final digest = sha1.convert(utf8.encode(sourceStamp)).toString();
    final frameDirectory = Directory(
      p.join(cacheRoot, 'gallery', 'video-analysis-frames'),
    );
    await frameDirectory.create(recursive: true);
    final frames = [
      for (var index = 0; index < 3; index++)
        File(p.join(frameDirectory.path, '$digest-$index.jpg')),
    ];
    if (frames.every((frame) => frame.existsSync() && frame.lengthSync() > 0)) {
      return frames.map((frame) => frame.path).toList(growable: false);
    }

    final probe = await Process.run('ffprobe', [
      '-v',
      'error',
      '-show_entries',
      'format=duration',
      '-of',
      'default=noprint_wrappers=1:nokey=1',
      asset.path,
    ]).timeout(const Duration(seconds: 8));
    if (probe.exitCode != 0) {
      throw ProcessException(
        'ffprobe',
        [asset.path],
        probe.stderr.toString(),
        probe.exitCode,
      );
    }
    final duration = double.tryParse(probe.stdout.toString().trim());
    if (duration == null || !duration.isFinite || duration <= 0) {
      throw StateError('Could not read the duration of ${asset.name}.');
    }

    for (var index = 0; index < frames.length; index++) {
      final timestamp = (duration * (index + 1) / (frames.length + 1))
          .toStringAsFixed(3);
      final result = await Process.run('ffmpeg', [
        '-y',
        '-ss',
        timestamp,
        '-i',
        asset.path,
        '-frames:v',
        '1',
        '-vf',
        'scale=640:-2',
        '-q:v',
        '3',
        frames[index].path,
      ]).timeout(const Duration(seconds: 20));
      if (result.exitCode != 0 ||
          !await frames[index].exists() ||
          await frames[index].length() == 0) {
        throw ProcessException(
          'ffmpeg',
          [asset.path, timestamp],
          result.stderr.toString(),
          result.exitCode,
        );
      }
    }
    return frames.map((frame) => frame.path).toList(growable: false);
  }

  Future<String?> videoThumbnail(MediaAsset asset) async {
    if (asset.kind != MediaKind.video) return null;
    final thumbnailDirectory = _videoThumbnailDirectory();
    if (thumbnailDirectory == null) return null;
    await thumbnailDirectory.create(recursive: true);
    final digest = _videoCacheDigest(asset);
    final thumbnail = File(p.join(thumbnailDirectory.path, '$digest.jpg'));
    if (await thumbnail.exists() && await thumbnail.length() > 0) {
      return thumbnail.path;
    }
    final probe = await Process.run('ffprobe', [
      '-v',
      'error',
      '-show_entries',
      'format=duration',
      '-of',
      'default=noprint_wrappers=1:nokey=1',
      asset.path,
    ]).timeout(const Duration(seconds: 8));
    if (probe.exitCode != 0) return null;
    final duration = double.tryParse(probe.stdout.toString().trim()) ?? 0;
    final timestamp = duration > 8 ? '00:00:02' : '00:00:00';
    final result = await Process.run('ffmpeg', [
      '-y',
      '-ss',
      timestamp,
      '-i',
      asset.path,
      '-frames:v',
      '1',
      '-vf',
      'scale=640:-2',
      '-q:v',
      '3',
      thumbnail.path,
    ]).timeout(const Duration(seconds: 20));
    if (result.exitCode != 0 || !await thumbnail.exists()) return null;
    return thumbnail.path;
  }

  Future<Duration?> videoDuration(MediaAsset asset) async {
    if (asset.kind != MediaKind.video) return null;
    final thumbnailDirectory = _videoThumbnailDirectory();
    if (thumbnailDirectory == null) return null;
    await thumbnailDirectory.create(recursive: true);
    final cachePath = p.join(
      thumbnailDirectory.path,
      '${_videoCacheDigest(asset)}.duration',
    );
    final cachedFile = File(cachePath);
    if (await cachedFile.exists()) {
      final cachedMicros = int.tryParse(await cachedFile.readAsString());
      if (cachedMicros != null && cachedMicros >= 0) {
        return Duration(microseconds: cachedMicros);
      }
    }

    final probe = await Process.run('ffprobe', [
      '-v',
      'error',
      '-show_entries',
      'format=duration',
      '-of',
      'default=noprint_wrappers=1:nokey=1',
      asset.path,
    ]).timeout(const Duration(seconds: 8));
    if (probe.exitCode != 0) {
      throw ProcessException(
        'ffprobe',
        [asset.path],
        probe.stderr.toString(),
        probe.exitCode,
      );
    }
    final seconds = double.tryParse(probe.stdout.toString().trim());
    if (seconds == null || !seconds.isFinite || seconds < 0) {
      throw StateError('Could not read the duration of ${asset.name}.');
    }
    final duration = Duration(microseconds: (seconds * 1000000).round());
    await cachedFile.writeAsString(
      duration.inMicroseconds.toString(),
      flush: true,
    );
    return duration;
  }

  Directory? _videoThumbnailDirectory() {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return null;
    final config = Platform.environment['XDG_CACHE_HOME'];
    final cacheRoot = config == null || config.isEmpty
        ? p.join(home, '.cache')
        : config;
    return Directory(p.join(cacheRoot, 'gallery', 'video-thumbnails'));
  }

  String _videoCacheDigest(MediaAsset asset) {
    final sourceStamp =
        '${asset.path}:${asset.modifiedAt.microsecondsSinceEpoch}:${asset.size}';
    return sha1.convert(utf8.encode(sourceStamp)).toString();
  }

  String _uniquePath(String directory, String filename) {
    final initial = p.join(directory, filename);
    if (!_pathExists(initial)) return initial;
    final stem = p.basenameWithoutExtension(filename);
    final extension = p.extension(filename);
    for (var index = 1; index < 100000; index++) {
      final candidate = p.join(directory, '$stem ($index)$extension');
      if (!_pathExists(candidate)) return candidate;
    }
    throw StateError('Could not find a unique filename for $filename.');
  }

  Future<String> _reserveUniqueFilePath(
    String directory,
    String filename,
  ) async {
    for (var index = 0; index < 100000; index++) {
      final candidate = _uniquePath(directory, filename);
      try {
        await File(candidate).create(exclusive: true);
        return candidate;
      } on FileSystemException {
        if (!_pathExists(candidate)) rethrow;
      }
    }
    throw StateError('Could not find a unique filename for $filename.');
  }

  bool _pathExists(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) !=
      FileSystemEntityType.notFound;

  Future<bool> _isLibraryDirectory(String root, String directory) async {
    if (!p.equals(root, directory) && !p.isWithin(root, directory)) {
      return false;
    }
    if (!await Directory(root).exists()) return false;
    if (p.equals(root, directory)) return true;
    var current = root;
    for (final part in p.split(p.relative(directory, from: root))) {
      current = p.join(current, part);
      if (await FileSystemEntity.type(current, followLinks: false) !=
          FileSystemEntityType.directory) {
        return false;
      }
    }
    return true;
  }

  Future<bool> _isManagedVisibleFolder(String root, String path) async {
    if (p.equals(root, path) || !await _isLibraryDirectory(root, path)) {
      return false;
    }
    final relativePath = p.relative(path, from: root);
    return !p.split(relativePath).any((part) => part.startsWith('.'));
  }
}

String normalizedMediaName(String currentName, String requested) {
  final name = requested.trim();
  if (name.isEmpty ||
      name == '.' ||
      name == '..' ||
      name.contains('/') ||
      name.contains(r'\') ||
      name.contains(RegExp(r'[\x00-\x1f]'))) {
    throw const FormatException('Enter a filename without a folder path.');
  }
  final extension = p.extension(currentName).toLowerCase();
  final requestedExtension = p.extension(name).toLowerCase();
  if (requestedExtension.isNotEmpty && requestedExtension != extension) {
    throw const FormatException(
      'Keep the original file extension when renaming.',
    );
  }
  return requestedExtension.isEmpty ? '$name$extension' : name;
}
