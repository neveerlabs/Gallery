import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../models/media_asset.dart';

class LocalLibrary {
  LocalLibrary({String? settingsPath})
    : _settingsFile = File(settingsPath ?? _settingsPath());

  final File _settingsFile;
  static const _maxItems = 20000;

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

  Future<void> saveRoot(String root) async {
    final settings = await _readSettings();
    settings['mediaRoot'] = p.normalize(root);
    await _writeSettings(settings);
  }

  Future<void> saveApiKeys(List<String> keys) async {
    final settings = await _readSettings();
    settings['geminiApiKeys'] = keys;
    await _writeSettings(settings);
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
    await for (final entity in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (assets.length >= _maxItems) break;
      final relative = p.relative(entity.path, from: root);
      if (p.split(relative).any((part) => part.startsWith('.'))) continue;
      if (entity is! File ||
          await FileSystemEntity.type(entity.path, followLinks: false) ==
              FileSystemEntityType.link) {
        continue;
      }
      if (MediaAsset.kindForPath(entity.path) == null) continue;
      assets.add(await MediaAsset.fromFile(entity, root: root));
    }
    assets.sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
    return assets;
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
    final result = await Process.run('gio', ['trash', asset.path]);
    if (result.exitCode != 0) {
      throw ProcessException(
        'gio',
        ['trash', asset.path],
        result.stderr.toString(),
        result.exitCode,
      );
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
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return null;
    final config = Platform.environment['XDG_CACHE_HOME'];
    final cacheRoot = config == null || config.isEmpty
        ? p.join(home, '.cache')
        : config;
    final thumbnailDirectory = Directory(
      p.join(cacheRoot, 'gallery', 'video-thumbnails'),
    );
    await thumbnailDirectory.create(recursive: true);
    final sourceStamp =
        '${asset.path}:${asset.modifiedAt.microsecondsSinceEpoch}:${asset.size}';
    final digest = sha1.convert(utf8.encode(sourceStamp)).toString();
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

  String _uniquePath(String directory, String filename) {
    final initial = p.join(directory, filename);
    if (!File(initial).existsSync()) return initial;
    final stem = p.basenameWithoutExtension(filename);
    final extension = p.extension(filename);
    for (var index = 1; index < 100000; index++) {
      final candidate = p.join(directory, '$stem ($index)$extension');
      if (!File(candidate).existsSync()) return candidate;
    }
    throw StateError('Could not find a unique filename for $filename.');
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
