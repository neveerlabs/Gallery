import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:path/path.dart' as p;

import 'models/media_asset.dart';
import 'models/media_analysis.dart';
import 'services/chat_store.dart';
import 'services/gemini_service.dart';
import 'services/local_library.dart';

const _ink = Color(0xFF20231F);
const _muted = Color(0xFF70766E);
const _green = Color(0xFF456C4B);
const _justifiedRowHeight = 190.0;

class GalleryApp extends StatefulWidget {
  const GalleryApp({super.key, this.library, this.chatStore});

  final LocalLibrary? library;
  final ChatStore? chatStore;

  @override
  State<GalleryApp> createState() => _GalleryAppState();
}

class _GalleryAppState extends State<GalleryApp> {
  bool _darkMode = true;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Gallery',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      useMaterial3: true,
      visualDensity: VisualDensity.compact,
      colorScheme: ColorScheme.fromSeed(
        seedColor: _darkMode ? const Color(0xFFA8C7FA) : _green,
        surface: _darkMode ? const Color(0xFF191C20) : Colors.white,
        brightness: _darkMode ? Brightness.dark : Brightness.light,
      ),
      scaffoldBackgroundColor: _darkMode
          ? const Color(0xFF111315)
          : const Color(0xFFF8F9FA),
      textTheme: (_darkMode ? ThemeData.dark() : ThemeData.light()).textTheme
          .apply(
            bodyColor: _darkMode ? const Color(0xFFE3E5E8) : _ink,
            displayColor: _darkMode ? const Color(0xFFE3E5E8) : _ink,
          ),
      snackBarTheme: const SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
      ),
    ),
    home: GalleryHome(
      library: widget.library,
      chatStore: widget.chatStore,
      darkMode: _darkMode,
      onToggleTheme: () => setState(() => _darkMode = !_darkMode),
    ),
  );
}

class GalleryHome extends StatefulWidget {
  const GalleryHome({
    super.key,
    this.library,
    this.chatStore,
    this.darkMode = false,
    this.onToggleTheme,
  });

  final LocalLibrary? library;
  final ChatStore? chatStore;
  final bool darkMode;
  final VoidCallback? onToggleTheme;

  @override
  State<GalleryHome> createState() => _GalleryHomeState();
}

class _GalleryHomeState extends State<GalleryHome> with WidgetsBindingObserver {
  late final _library = widget.library ?? LocalLibrary();
  late final _chatStore = widget.chatStore ?? ChatStore();
  late final _gemini = GeminiService(_library, chatStore: _chatStore);
  final _searchController = TextEditingController();
  final _chatController = TextEditingController();
  final _chatScrollController = ScrollController();
  final _analysisNotifier = ValueNotifier<Map<String, MediaAnalysis>>({});
  final _favorites = <String>{};
  Future<void> _favoritesSaveQueue = Future<void>.value();
  final _selectedPaths = <String>{};
  final _selectedFolders = <String>{};
  final List<_UndoAction> _undoStack = [];
  final _messages = <_ChatMessage>[];
  final _errorNotifications = <_ErrorNotification>[];
  int _unreadErrorCount = 0;
  final _attachments = <String>[];
  Map<String, MediaAnalysis> _analyses = {};
  _GallerySection _section = _GallerySection.photos;
  String? _selectedFolderPath;
  String? _root;
  MediaAsset? _chatContext;
  List<MediaAsset> _assets = [];
  List<TrashEntry> _trashEntries = [];
  List<String> _knownFolders = ['Root folder'];
  bool _loading = true;
  bool _scanning = false;
  bool _movingMedia = false;
  bool _scanQueued = false;
  bool _trashLoading = false;
  int _trashLoadGeneration = 0;
  bool _chatOpen = false;
  bool _pickingFiles = false;
  bool _draggingSupportedFiles = false;
  String? _toastMessage;
  String? _toastCopyText;
  bool _toastIsError = false;
  VoidCallback? _toastUndoAction;
  bool _lockedPinConfigured = false;
  bool _lockedUnlocked = false;
  bool _lockedWindowUnfocused = false;
  bool _lockedAssetsRefreshing = false;
  bool _lockedAssetsRefreshQueued = false;
  int _lockedSession = 0;
  bool _chatLoaded = false;
  bool _analysisCacheLoaded = false;
  bool _sending = false;
  bool _analysisRunning = false;
  int _analysisFailed = 0;
  String? _analysisCurrentPath;
  String? _analysisCurrentName;
  String? _analysisLastError;
  int _cachedKeyCount = 0;
  final Queue<({MediaAsset asset, String root})> _analysisQueue = Queue();
  final Set<String> _analysisQueuedPaths = {};
  final Set<String> _lockedAnalysisPaths = {};
  List<MediaAsset> _lockedAssets = [];
  Timer? _lockedIdleTimer;
  Timer? _toastTimer;
  OverlayEntry? _toastOverlayEntry;
  bool _lockedViewerOpen = false;
  StreamSubscription<FileSystemEvent>? _folderWatcher;
  StreamSubscription<FileSystemEvent>? _lockedFolderWatcher;
  Timer? _folderDebounce;
  Timer? _lockedFolderDebounce;
  Future<void>? _chatLoadFuture;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    GestureBinding.instance.pointerRouter.addGlobalRoute(
      _handleGlobalPointerEvent,
    );
    HardwareKeyboard.instance.addHandler(_handleGlobalKeyEvent);
    _initialize();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    GestureBinding.instance.pointerRouter.removeGlobalRoute(
      _handleGlobalPointerEvent,
    );
    HardwareKeyboard.instance.removeHandler(_handleGlobalKeyEvent);
    _lockedIdleTimer?.cancel();
    _toastTimer?.cancel();
    _removeToastOverlay();
    _folderWatcher?.cancel();
    _lockedFolderWatcher?.cancel();
    _folderDebounce?.cancel();
    _lockedFolderDebounce?.cancel();
    _searchController.dispose();
    _chatController.dispose();
    _chatScrollController.dispose();
    _analysisNotifier.dispose();
    super.dispose();
  }

  Future<void> _initialize() async {
    try {
      final root = await _library.readRoot();
      final keys = await _library.readApiKeys();
      final storedFavorites = await _library.readFavoritePaths();
      final hasLockedPin = await _library.hasLockedPin();
      var assets = <MediaAsset>[];
      var folders = <String>['Root folder'];
      if (root != null) {
        assets = await _library.scan(root);
        folders = await _library.listFolders(root);
      }
      final favorites = storedFavorites.map(_normalizePath).toSet();
      var favoritesChanged = favorites.length != storedFavorites.length;
      if (root != null) {
        final rootPath = _normalizePath(root);
        final lockedPath = _normalizePath(p.join(rootPath, '.locked'));
        final currentPaths = assets
            .map((asset) => _normalizePath(asset.path))
            .toSet();
        final previousCount = favorites.length;
        favorites.removeWhere((path) {
          final inRoot = p.equals(rootPath, path) || p.isWithin(rootPath, path);
          final inLocked =
              p.equals(lockedPath, path) || p.isWithin(lockedPath, path);
          return inRoot && !inLocked && !currentPaths.contains(path);
        });
        favoritesChanged =
            favoritesChanged || favorites.length != previousCount;
      }
      if (mounted) {
        setState(() {
          _assets = assets;
          _knownFolders = folders;
          _favorites
            ..clear()
            ..addAll(favorites);
          _root = root;
          _lockedPinConfigured = hasLockedPin;
          _cachedKeyCount = keys.length;
          _loading = false;
        });
        if (favoritesChanged) await _persistFavorites();
        if (root != null) {
          _startFolderWatcher(root);
          unawaited(_scan());
          if (keys.isNotEmpty) {
            unawaited(_queueMediaAnalysis(root, assets));
          }
        }
      }
      if (keys.isEmpty && mounted && _messages.isEmpty) {
        _messages.add(
          _ChatMessage.model(
            'Gemini is optional. Add one or more API keys in Settings to chat or create images.',
          ),
        );
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
      });
      _showError('Could not load Gallery settings or Favorites: $error');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _lockedWindowUnfocused = false;
      _lockedIdleTimer?.cancel();
      return;
    }
    if (_pickingFiles) return;
    if (_section == _GallerySection.locked && _lockedUnlocked) {
      final becameUnfocused = !_lockedWindowUnfocused;
      _lockedWindowUnfocused = true;
      if (becameUnfocused) _refreshLockedIdleTimer();
    }
  }

  void _handleGlobalPointerEvent(PointerEvent event) {
    if (event is PointerDownEvent ||
        event is PointerMoveEvent ||
        event is PointerHoverEvent ||
        event is PointerSignalEvent) {
      _refreshLockedIdleTimer();
    }
  }

  bool _handleGlobalKeyEvent(KeyEvent event) {
    _refreshLockedIdleTimer();
    if (event is! KeyDownEvent || _isTextInputFocused) return false;
    final hasPrimaryModifier =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    if (hasPrimaryModifier &&
        _section == _GallerySection.trash &&
        event.logicalKey == LogicalKeyboardKey.keyA) {
      _toggleSelectAllTrash();
      return true;
    }
    if (hasPrimaryModifier &&
        _section != _GallerySection.trash &&
        event.logicalKey == LogicalKeyboardKey.keyZ &&
        _undoStack.isNotEmpty) {
      unawaited(_undoLatest());
      return true;
    }
    return false;
  }

  bool get _isTextInputFocused {
    final focusContext = FocusManager.instance.primaryFocus?.context;
    return focusContext != null &&
        (focusContext.widget is EditableText ||
            focusContext.findAncestorWidgetOfExactType<EditableText>() != null);
  }

  void _toggleSelectAllTrash() {
    if (_trashEntries.isEmpty) return;
    final paths = _trashEntries.map((entry) => entry.selectionKey).toSet();
    setState(() {
      if (_selectedPaths.length == paths.length &&
          _selectedPaths.containsAll(paths)) {
        _selectedPaths.clear();
      } else {
        _selectedFolders.clear();
        _selectedPaths
          ..clear()
          ..addAll(paths);
      }
    });
  }

  void _refreshLockedIdleTimer() {
    if (!_lockedUnlocked ||
        _section != _GallerySection.locked ||
        !_lockedWindowUnfocused ||
        _pickingFiles) {
      return;
    }
    _lockedIdleTimer?.cancel();
    _lockedIdleTimer = Timer(const Duration(minutes: 1), () {
      if (_lockedWindowUnfocused &&
          _section == _GallerySection.locked &&
          _lockedUnlocked &&
          !_pickingFiles) {
        _lockLockedFolder();
      }
    });
  }

  void _lockLockedFolder() {
    _lockedSession++;
    _lockedAssetsRefreshQueued = false;
    _lockedIdleTimer?.cancel();
    _lockedFolderWatcher?.cancel();
    _lockedFolderWatcher = null;
    _lockedFolderDebounce?.cancel();
    _lockedWindowUnfocused = false;
    if (!_lockedUnlocked && _lockedAssets.isEmpty) return;
    if (_lockedViewerOpen && mounted) {
      _lockedViewerOpen = false;
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
    if (!mounted) {
      _lockedUnlocked = false;
      _lockedAssets = [];
      _selectedPaths.clear();
      _selectedFolders.clear();
      return;
    }
    setState(() {
      _lockedUnlocked = false;
      _lockedAssets = [];
      _selectedPaths.clear();
      _selectedFolders.clear();
    });
  }

  Future<void> _openLockedFolder() async {
    final root = _root;
    if (root == null) {
      _showMessage('Choose a library folder before opening Locked.');
      return;
    }
    if (_section == _GallerySection.locked && _lockedUnlocked) return;
    _lockLockedFolder();
    try {
      final hasPin = await _library.hasLockedPin();
      if (!mounted) return;
      setState(() {
        _section = _GallerySection.locked;
        _selectedFolderPath = null;
        _selectedPaths.clear();
        _selectedFolders.clear();
        _searchController.clear();
        _lockedPinConfigured = hasPin;
      });
    } catch (error) {
      _showError('Could not read Locked Folder settings: $error');
    }
  }

  Future<bool> _unlockLockedFolder(
    String pin, {
    required bool createPin,
  }) async {
    final root = _root;
    if (root == null) return false;
    final session = _lockedSession;
    try {
      if (createPin) {
        await _library.saveLockedPin(pin);
      } else if (!await _library.verifyLockedPin(pin)) {
        return false;
      }
      final assets = await _library.listLocked(root, unlocked: true);
      if (!mounted || session != _lockedSession) return false;
      final paths = assets.map((asset) => asset.path).toSet();
      final lockedPath = _normalizePath(p.join(root, '.locked'));
      final currentPaths = paths.map(_normalizePath).toSet();
      final missingFavorites = _favorites.where((path) {
        return _isWithinPath(lockedPath, path) && !currentPaths.contains(path);
      }).toSet();
      if (paths.isNotEmpty) {
        await _chatStore.removeMediaReferences(paths);
        await _library.removeSemanticIndexEntries(paths);
      }
      if (missingFavorites.isNotEmpty) {
        await _purgeDeletedMedia(missingFavorites.toSet());
      }
      if (!mounted || session != _lockedSession) return false;
      var favoritesChanged = false;
      _lockedSession++;
      final unlockedSession = _lockedSession;
      setState(() {
        favoritesChanged = _removeFavoritePaths(missingFavorites);
        _forgetAiReferences(paths);
        _lockedPinConfigured = true;
        _lockedAssets = assets;
        _lockedUnlocked = true;
        _lockedWindowUnfocused = false;
        _selectedPaths.clear();
      });
      if (favoritesChanged) await _persistFavorites();
      if (_lockedSession != unlockedSession || !_lockedUnlocked) return true;
      unawaited(_startLockedFolderWatcher(root, session: unlockedSession));
      _refreshLockedIdleTimer();
      return true;
    } catch (error) {
      _showError('Could not unlock the Locked Folder: $error');
      return false;
    }
  }

  Future<bool> _confirmPinReset() async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Reset Locked Folder PIN?'),
          content: const Text(
            'You can set a new PIN after confirming. This does not delete '
            'files in the Locked Folder.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Reset PIN'),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _loadChatHistory() {
    if (_chatLoaded) return Future<void>.value();
    return _chatLoadFuture ??= _readChatHistory();
  }

  Future<void> _readChatHistory() async {
    try {
      final savedMessages = await _chatStore.loadMessages();
      if (!mounted) return;
      setState(() {
        _messages
          ..clear()
          ..addAll(savedMessages.map(_ChatMessage.fromRecord));
        if (savedMessages.isEmpty && _cachedKeyCount == 0) {
          _messages.add(
            _ChatMessage.model(
              'Gemini is optional. Add one or more API keys in Settings to chat or create images.',
            ),
          );
        }
        _chatLoaded = true;
      });
      _scrollChatToEnd();
    } catch (error) {
      if (mounted) _showError('Could not load saved chat history: $error');
      _chatLoaded = true;
    }
  }

  List<MediaAsset> get _filteredAssets {
    final query = _searchController.text.trim().toLowerCase();
    return _assets
        .where((asset) {
          final sectionMatches = switch (_section) {
            _GallerySection.photos => true,
            _GallerySection.favorites => _favorites.contains(
              _normalizePath(asset.path),
            ),
            _GallerySection.videos => asset.kind == MediaKind.video,
            _GallerySection.generated => asset.kind == MediaKind.generated,
            _GallerySection.folders => true,
            _GallerySection.trash => false,
            _GallerySection.locked => false,
          };
          final queryMatches =
              query.isEmpty ||
              asset.name.toLowerCase().contains(query) ||
              asset.path.toLowerCase().contains(query) ||
              mediaAnalysisDocument(_analyses[asset.path])
                  .toLowerCase()
                  .contains(query);
          final folderMatches =
              _selectedFolderPath == null ||
              p.equals(p.dirname(asset.path), _selectedFolderPath!);
          return sectionMatches && queryMatches && folderMatches;
        })
        .toList(growable: false);
  }

  Map<String, List<MediaAsset>> get _folderGroups {
    final root = _root;
    final groups = <String, List<MediaAsset>>{};
    for (final folder in _knownFolders) {
      groups[folder] = [];
    }
    for (final asset in _filteredAssets) {
      final directory = p.dirname(asset.path);
      final name = root == null || p.equals(directory, root)
          ? 'Root folder'
          : p.relative(directory, from: root);
      groups.putIfAbsent(name, () => []).add(asset);
    }
    return groups;
  }

  void _startFolderWatcher(String root) {
    _folderWatcher?.cancel();
    _folderDebounce?.cancel();
    final lockedDirectory = p.normalize(p.absolute(p.join(root, '.locked')));
    _folderWatcher = _library
        .watchRoot(root)
        .listen(
          (event) {
            if (_root != root) return;
            final changedPath = p.normalize(p.absolute(event.path));
            if (p.equals(changedPath, lockedDirectory) ||
                p.isWithin(lockedDirectory, changedPath)) {
              return;
            }
            _folderDebounce?.cancel();
            _folderDebounce = Timer(const Duration(milliseconds: 500), () {
              if (mounted) _scan();
            });
          },
          onError: (Object error) {
            if (_root == root) {
              _showError('Could not watch this folder: $error');
              _folderDebounce?.cancel();
              _folderDebounce = Timer(const Duration(milliseconds: 250), () {
                if (mounted) _scan();
              });
            }
          },
        );
  }

  Future<void> _startLockedFolderWatcher(
    String root, {
    required int session,
  }) async {
    _lockedFolderWatcher?.cancel();
    _lockedFolderWatcher = null;
    _lockedFolderDebounce?.cancel();
    try {
      final events = await _library.watchLocked(root);
      if (!mounted ||
          !_lockedUnlocked ||
          _section != _GallerySection.locked ||
          _root != root ||
          _lockedSession != session) {
        return;
      }
      final lockedDirectory = p.normalize(p.absolute(p.join(root, '.locked')));
      _lockedFolderWatcher = events.listen(
        (event) {
          if (_root != root ||
              !_lockedUnlocked ||
              _section != _GallerySection.locked ||
              _lockedSession != session) {
            return;
          }
          final changedPath = p.normalize(p.absolute(event.path));
          if (!p.equals(changedPath, lockedDirectory) &&
              !p.isWithin(lockedDirectory, changedPath)) {
            return;
          }
          _lockedFolderDebounce?.cancel();
          _lockedFolderDebounce = Timer(
            const Duration(milliseconds: 350),
            () => _refreshLockedAssets(root, session: session),
          );
        },
        onError: (Object error) {
          if (_root == root && _lockedUnlocked && _lockedSession == session) {
            _showError('Could not watch the Locked Folder: $error');
            _lockedFolderDebounce?.cancel();
            _lockedFolderDebounce = Timer(
              const Duration(milliseconds: 250),
              () => _refreshLockedAssets(root, session: session),
            );
          }
        },
      );
      unawaited(_refreshLockedAssets(root, session: session));
    } catch (error) {
      if (_root == root && _lockedUnlocked && _lockedSession == session) {
        _showError('Could not watch the Locked Folder: $error');
      }
    }
  }

  Future<void> _refreshLockedAssets(String root, {required int session}) async {
    if (!mounted ||
        !_lockedUnlocked ||
        _section != _GallerySection.locked ||
        _root != root ||
        _lockedSession != session) {
      return;
    }
    if (_lockedAssetsRefreshing) {
      _lockedAssetsRefreshQueued = true;
      return;
    }
    _lockedAssetsRefreshing = true;
    try {
      final assets = await _library.listLocked(root, unlocked: true);
      if (!mounted ||
          !_lockedUnlocked ||
          _section != _GallerySection.locked ||
          _root != root ||
          _lockedSession != session) {
        return;
      }
      final currentPaths = assets
          .map((asset) => _normalizePath(asset.path))
          .toSet();
      final previousPaths = {
        for (final asset in _lockedAssets)
          _normalizePath(asset.path): asset.path,
      };
      final removedPaths = previousPaths.keys
          .toSet()
          .difference(currentPaths)
          .map((path) => previousPaths[path]!)
          .toSet();
      final lockedPath = _normalizePath(p.join(root, '.locked'));
      final missingFavorites = _favorites.where((path) {
        final normalized = _normalizePath(path);
        return _isWithinPath(lockedPath, normalized) &&
            !currentPaths.contains(normalized);
      }).toSet();
      final pathsToPurge = {...removedPaths, ...missingFavorites};
      var favoritesChanged = false;
      setState(() {
        _lockedAssets = assets;
        if (pathsToPurge.isNotEmpty) {
          favoritesChanged = _removeFavoritePaths(pathsToPurge);
          _forgetAiReferences(pathsToPurge);
        }
        _selectedPaths.removeWhere((path) {
          final normalized = _normalizePath(path);
          return _isWithinPath(lockedPath, normalized) &&
              !currentPaths.contains(normalized);
        });
      });
      if (pathsToPurge.isNotEmpty) {
        await _purgeDeletedMedia(pathsToPurge);
      }
      if (favoritesChanged) await _persistFavorites();
    } catch (error) {
      _showError('Could not sync Locked Folder changes: $error');
    } finally {
      _lockedAssetsRefreshing = false;
      if (mounted && _lockedAssetsRefreshQueued) {
        _lockedAssetsRefreshQueued = false;
        if (_lockedUnlocked &&
            _section == _GallerySection.locked &&
            _root == root &&
            _lockedSession == session) {
          unawaited(_refreshLockedAssets(root, session: session));
        }
      }
    }
  }

  Future<void> _chooseRoot() async {
    _lockLockedFolder();
    try {
      final selected = await _library.chooseRoot();
      if (selected == null || selected.isEmpty || !mounted) return;
      if (_root != null && _root != selected) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Change media folder?'),
            content: Text('Gallery will switch to:\n$selected'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Change folder'),
              ),
            ],
          ),
        );
        if (confirmed != true) return;
      }
      await _library.saveRoot(selected);
      _folderWatcher?.cancel();
      _startFolderWatcher(selected);
      setState(() {
        _root = selected;
        _assets = [];
        _selectedFolderPath = null;
        _searchController.clear();
        _selectedPaths.clear();
        _selectedFolders.clear();
        _scanning = false;
      });
      await _scan();
    } catch (error) {
      _showError('Could not choose that folder: $error');
    }
  }

  Future<void> _scan() async {
    final root = _root;
    if (root == null) return;
    if (_movingMedia) {
      _scanQueued = true;
      return;
    }
    if (_scanning) {
      _scanQueued = true;
      return;
    }
    setState(() => _scanning = true);
    try {
      final assets = await _library.scan(root);
      final folders = await _library.listFolders(root);
      if (!mounted || _root != root) return;
      final previousPaths = {
        for (final asset in _assets) _normalizePath(asset.path): asset.path,
      };
      final currentPaths = assets
          .map((asset) => _normalizePath(asset.path))
          .toSet();
      final removedFavoritePaths = previousPaths.keys.toSet().difference(
        currentPaths,
      );
      final removedPaths = removedFavoritePaths
          .map((path) => previousPaths[path]!)
          .toSet();
      var selectedFolderExists = true;
      final selectedFolder = _selectedFolderPath;
      if (selectedFolder != null) {
        try {
          selectedFolderExists = await Directory(selectedFolder).exists();
        } catch (error) {
          _showError('Could not inspect the selected folder: $error');
        }
      }
      if (!mounted || _root != root) return;
      var favoritesChanged = false;
      setState(() {
        _assets = assets;
        _knownFolders = folders;
        _selectedFolders.removeWhere((folder) => !folders.contains(folder));
        if (removedPaths.isNotEmpty) {
          favoritesChanged = _removeFavoritePaths(removedFavoritePaths);
          _selectedPaths.removeAll(removedPaths);
          _forgetAiReferences(removedPaths);
        }
        if (!selectedFolderExists && _selectedFolderPath == selectedFolder) {
          _selectedFolderPath = null;
        }
      });
      if (removedPaths.isNotEmpty) {
        await _purgeDeletedMedia(removedPaths);
      }
      if (favoritesChanged) await _persistFavorites();
      if (!mounted || _root != root) return;
      setState(() => _scanning = false);
      unawaited(_queueMediaAnalysis(root, assets));
    } catch (error) {
      if (!mounted || _root != root) return;
      setState(() => _scanning = false);
      _showError('Could not scan this folder: $error');
    } finally {
      if (mounted && _scanQueued) {
        _scanQueued = false;
        _scan();
      }
    }
  }

  Future<bool> _refreshTrash() async {
    final root = _root;
    if (!mounted || root == null) return false;
    final generation = ++_trashLoadGeneration;
    setState(() => _trashLoading = true);
    try {
      final entries = await _library.listTrash(root);
      if (!mounted || generation != _trashLoadGeneration || _root != root) {
        return false;
      }
      setState(() {
        _trashEntries = entries;
        if (_section == _GallerySection.trash) {
          final currentKeys = entries
              .map((entry) => entry.selectionKey)
              .toSet();
          _selectedPaths.removeWhere((path) => !currentKeys.contains(path));
        }
      });
      return true;
    } catch (error) {
      if (mounted && generation == _trashLoadGeneration) {
        _showError('Could not load Trash: $error');
      }
      return false;
    } finally {
      if (mounted && generation == _trashLoadGeneration) {
        setState(() => _trashLoading = false);
      }
    }
  }

  Future<void> _addMedia() async {
    final root = _root;
    if (root == null) {
      await _chooseRoot();
      return;
    }
    if (_pickingFiles) return;
    final lockedMode = _section == _GallerySection.locked && _lockedUnlocked;
    if (_section == _GallerySection.locked && !lockedMode) {
      _showMessage('Unlock the Locked Folder before adding files.');
      return;
    }
    List<String> paths;
    _pickingFiles = true;
    _lockedIdleTimer?.cancel();
    try {
      final result = await FilePicker.pickFiles(
        dialogTitle: lockedMode
            ? 'Add photos and videos to Locked Folder'
            : 'Add photos and videos to Gallery',
        type: FileType.custom,
        allowedExtensions: [
          ...MediaAsset.imageExtensions,
          ...MediaAsset.videoExtensions,
        ],
      );
      paths = result.map((file) => file.path).whereType<String>().toList();
    } catch (error) {
      _showError('Could not choose media files: $error');
      return;
    } finally {
      _pickingFiles = false;
      if (mounted && _lockedUnlocked) _refreshLockedIdleTimer();
    }
    if (paths.isEmpty) return;
    try {
      await _importMediaPaths(root, paths, lockedMode: lockedMode);
    } catch (error) {
      _showError('Could not add media: $error');
    }
  }

  Future<void> _importMediaPaths(
    String root,
    List<String> paths, {
    required bool lockedMode,
  }) async {
    if (lockedMode) {
      if (!_lockedUnlocked) {
        _showMessage('Unlock the Locked Folder before adding files.');
        return;
      }
      final rootPath = p.normalize(p.absolute(root));
      final lockedPath = p.join(rootPath, '.locked');
      final internalPaths = <String>{};
      final externalPaths = <String>[];
      for (final path in paths) {
        final normalizedPath = p.normalize(p.absolute(path));
        if (p.isWithin(lockedPath, normalizedPath)) continue;
        if (p.isWithin(rootPath, normalizedPath)) {
          internalPaths.add(normalizedPath);
        } else {
          externalPaths.add(path);
        }
      }

      final assetsByPath = {
        for (final asset in _assets) p.normalize(p.absolute(asset.path)): asset,
      };
      final assetsToLock = internalPaths
          .map((path) => assetsByPath[path])
          .whereType<MediaAsset>()
          .toList(growable: false);
      if (assetsToLock.length != internalPaths.length) {
        throw FileSystemException(
          'Could not find one or more selected library files.',
          root,
        );
      }
      final initialAssetPaths = _assets.map((asset) => asset.path).toSet();
      if (assetsToLock.isNotEmpty) {
        await _moveToLocked(assetsToLock);
      }
      final movedCount = assetsToLock
          .where((asset) => !initialAssetPaths.contains(asset.path))
          .length;
      final imported = externalPaths.isEmpty
          ? const <MediaAsset>[]
          : await _library.importFilesToLocked(root, externalPaths);
      final lockedAssets = await _library.listLocked(root, unlocked: true);
      if (!mounted) return;
      setState(() => _lockedAssets = lockedAssets);
      final addedCount = movedCount + imported.length;
      if (addedCount > 0) {
        _showMessage('$addedCount media item(s) added to Locked Folder.');
      }
      return;
    }
    final imported = await _library.importFiles(root, paths);
    if (mounted) _showMessage('${imported.length} media item(s) added');
    await _scan();
  }

  void _handleDroppedFiles(List<String> paths) {
    if (_section == _GallerySection.trash) return;
    if (_section == _GallerySection.locked && !_lockedUnlocked) {
      _showMessage('Unlock the Locked Folder before adding files.');
      return;
    }
    final root = _root;
    if (root == null) {
      _showMessage('Choose a library folder before adding files.');
      return;
    }
    final supportedPaths = paths
        .where((path) => MediaAsset.kindForPath(path) != null)
        .toList(growable: false);
    if (supportedPaths.isEmpty) {
      _showMessage('Drop supported photo or video files to add them.');
      return;
    }
    unawaited(
      _importMediaPaths(
        root,
        supportedPaths,
        lockedMode: _section == _GallerySection.locked && _lockedUnlocked,
      ).catchError((Object error) {
        _showError('Could not add dropped media: $error');
      }),
    );
  }

  Future<void> _openSettings() async {
    _lockLockedFolder();
    await showDialog<void>(
      context: context,
      builder: (context) =>
          _SettingsDialog(library: _library, onError: _showError),
    );
    if (mounted) {
      try {
        final keys = await _library.readApiKeys();
        setState(() => _cachedKeyCount = keys.length);
        if (keys.isNotEmpty && _root != null) {
          unawaited(_queueMediaAnalysis(_root!, _assets, retryFailed: true));
        }
      } catch (error) {
        _showError('Could not reload Gemini settings: $error');
      }
    }
  }

  Future<void> _queueMediaAnalysis(
    String root,
    List<MediaAsset> assets, {
    bool retryFailed = false,
  }) async {
    if (!mounted || _cachedKeyCount == 0 || assets.isEmpty) return;
    final wasRunning = _analysisRunning;
    setState(() => _analysisRunning = true);
    try {
      final cached = await _chatStore.loadMediaAnalyses();
      var added = 0;
      for (final asset in assets) {
        if (_lockedAnalysisPaths.contains(asset.path) ||
            p.isWithin(
              p.join(p.absolute(root), '.locked'),
              p.absolute(asset.path),
            )) {
          continue;
        }
        final existing = cached[asset.path];
        if (existing != null &&
            existing.signature == mediaSignature(asset) &&
            (existing.succeeded || !retryFailed)) {
          continue;
        }
        if (_analysisQueuedPaths.add(asset.path)) {
          _analysisQueue.add((asset: asset, root: root));
          added++;
        }
      }
      if (!mounted) return;
      if (added == 0) {
        if (_analysisCurrentName == null && _analysisQueue.isEmpty) {
          setState(() => _analysisRunning = false);
        }
        return;
      }
      setState(() {
        if (!wasRunning) {
          _analysisFailed = 0;
          _analysisLastError = null;
        }
        _analysisRunning = true;
      });
      if (_analysisCurrentName == null) {
        unawaited(_processMediaAnalysisQueue());
      }
    } catch (error) {
      if (mounted && _analysisCurrentName == null && _analysisQueue.isEmpty) {
        setState(() => _analysisRunning = false);
      }
      _showError('Could not load background media-analysis cache: $error');
    }
  }

  Future<void> _processMediaAnalysisQueue() async {
    if (_analysisCurrentName != null) return;
    while (mounted && _analysisQueue.isNotEmpty) {
      final item = _analysisQueue.removeFirst();
      final asset = item.asset;
      if (mounted) {
        setState(() {
          _analysisCurrentPath = asset.path;
          _analysisCurrentName = asset.name;
        });
      }
      try {
        if (_lockedAnalysisPaths.contains(asset.path)) continue;
        final analysis = await _gemini.analyzeMedia(asset);
        if (_lockedAnalysisPaths.contains(asset.path)) continue;
        final renamed = await _library.renameFromAi(
          asset,
          analysis.suggestedName!,
          item.root,
        );
        final saved = MediaAnalysis(
          path: renamed.path,
          originalName: asset.name,
          signature: mediaSignature(renamed),
          description: analysis.description,
          subject: analysis.subject,
          visualPrompt: analysis.visualPrompt,
          composition: analysis.composition,
          lighting: analysis.lighting,
          colorPalette: analysis.colorPalette,
          cameraPerspective: analysis.cameraPerspective,
          textureDetails: analysis.textureDetails,
          sceneTags: analysis.sceneTags,
          poseTags: analysis.poseTags,
          clothingTags: analysis.clothingTags,
          expressionTags: analysis.expressionTags,
          subjectTags: analysis.subjectTags,
          suggestedName: analysis.suggestedName,
          tags: analysis.tags,
          confidence: analysis.confidence,
          photorealismScore: analysis.photorealismScore,
          visualQualityScore: analysis.visualQualityScore,
          error: null,
          analyzedAt: analysis.analyzedAt,
        );
        await _chatStore.saveMediaAnalysis(saved);
        if (renamed.path != asset.path) {
          await _chatStore.replaceMediaPath(asset.path, renamed.path);
          if (mounted) {
            var favoriteMoved = false;
            setState(() {
              _assets = _assets
                  .map((item) => item.path == asset.path ? renamed : item)
                  .toList(growable: false);
              favoriteMoved = _replaceFavoritePath(asset.path, renamed.path);
              if (_selectedPaths.remove(asset.path)) {
                _selectedPaths.add(renamed.path);
              }
              _analyses.remove(asset.path);
              _analyses[renamed.path] = saved;
              if (_chatContext?.path == asset.path) _chatContext = renamed;
              for (final message in _messages) {
                if (message.attachments.contains(asset.path)) {
                  message.attachments = message.attachments
                      .map((path) => path == asset.path ? renamed.path : path)
                      .toList(growable: false);
                }
                if (message.generated?.path == asset.path) {
                  message.generated = renamed;
                }
              }
              for (var index = 0; index < _attachments.length; index++) {
                if (_attachments[index] == asset.path) {
                  _attachments[index] = renamed.path;
                }
              }
            });
            if (favoriteMoved) await _persistFavorites();
          }
        } else if (mounted) {
          setState(() => _analyses[saved.path] = saved);
        }
      } catch (error) {
        if (_lockedAnalysisPaths.contains(asset.path)) continue;
        _analysisFailed++;
        _analysisLastError = '$error';
        _showError('AI analysis failed for ${asset.name}: $error');
        try {
          await _chatStore.saveMediaAnalysis(
            MediaAnalysis(
              path: asset.path,
              originalName: asset.name,
              signature: mediaSignature(asset),
              description: null,
              suggestedName: null,
              tags: const [],
              confidence: null,
              error: '$error',
              analyzedAt: DateTime.now().toUtc().toIso8601String(),
            ),
          );
        } catch (storageError) {
          if (mounted) {
            setState(() {
              _analysisRunning = false;
              _analysisCurrentName = null;
            });
            _showError(
              'Could not save AI-analysis status for ${asset.name}: $storageError',
            );
          }
          _analysisQueue.clear();
          break;
        }
      } finally {
        _analysisQueuedPaths.remove(asset.path);
        if (mounted) {
          setState(() {
            _analysisCurrentPath = null;
            _analysisCurrentName = null;
          });
        }
      }
    }
    if (!mounted) return;
    setState(() {
      _analysisCurrentPath = null;
      _analysisRunning = false;
    });
  }

  void _retryFailedMediaAnalysis() {
    final root = _root;
    if (root != null) {
      unawaited(_queueMediaAnalysis(root, _assets, retryFailed: true));
    }
  }

  Future<void> _openViewer(MediaAsset asset, {bool lockedMode = false}) async {
    if (!lockedMode) unawaited(_loadAnalysisCache());
    var current = asset;
    while (mounted && (!lockedMode || _lockedUnlocked)) {
      final currentAsset = current;
      final currentAssets = lockedMode ? _lockedAssets : _assets;
      final next = await showDialog<MediaAsset>(
        context: context,
        barrierColor: const Color(0xFF0B0D0F),
        builder: (context) {
          final index = currentAssets.indexWhere(
            (item) => item.path == currentAsset.path,
          );
          if (lockedMode) _lockedViewerOpen = true;
          return _MediaViewer(
            asset: currentAsset,
            analysis: lockedMode ? null : _analyses[currentAsset.path],
            analysisListenable: _analysisNotifier,
            favorite:
                !lockedMode &&
                _favorites.contains(_normalizePath(currentAsset.path)),
            lockedMode: lockedMode,
            previousAsset: index > 0 ? currentAssets[index - 1] : null,
            nextAsset: index >= 0 && index < currentAssets.length - 1
                ? currentAssets[index + 1]
                : null,
            onNavigate: (target) => Navigator.of(context).pop(target),
            onFavorite: () async {
              if (lockedMode) return;
              await _toggleFavorite(currentAsset);
            },
            onRename: () async {
              Navigator.of(context).pop();
              await _rename(currentAsset);
            },
            onTrash: () async {
              Navigator.of(context).pop();
              await _trash(currentAsset, lockedMode: lockedMode);
            },
            onMoveToLocked: () async {
              Navigator.of(context).pop();
              await _moveToLocked([currentAsset]);
            },
            onRestore: () async {
              Navigator.of(context).pop();
              await _restoreSelectedSingle(currentAsset);
            },
            onAskAi: () {
              _openChat(contextAsset: currentAsset);
              Navigator.of(context).pop();
            },
            onError: _showError,
          );
        },
      );
      if (lockedMode) _lockedViewerOpen = false;
      if (next == null || next.path == current.path) break;
      current = next;
    }
  }

  Future<void> _restoreSelectedSingle(MediaAsset asset) async {
    if (!_lockedUnlocked) return;
    if (!_selectedPaths.contains(asset.path)) {
      setState(() {
        _selectedPaths
          ..clear()
          ..add(asset.path);
      });
    }
    await _restoreSelected();
  }

  void _openChat({MediaAsset? contextAsset}) {
    _lockLockedFolder();
    setState(() {
      if (contextAsset != null) _chatContext = contextAsset;
      _chatOpen = true;
    });
    _loadChatHistory();
  }

  Future<void> _loadAnalysisCache() async {
    if (_analysisCacheLoaded) return;
    try {
      final analyses = await _chatStore.loadMediaAnalyses();
      if (!mounted) return;
      setState(() {
        _analyses = analyses;
        _analysisCacheLoaded = true;
        _analysisNotifier.value = analyses;
      });
    } catch (error) {
      _showError('Could not load local media descriptions: $error');
    }
  }

  void _onSearchChanged() {
    setState(() {});
    if (_searchController.text.trim().isNotEmpty) {
      unawaited(_loadAnalysisCache());
    }
  }

  void _toggleSelection(MediaAsset asset) {
    setState(() {
      if (!_selectedPaths.add(asset.path)) _selectedPaths.remove(asset.path);
    });
  }

  void _toggleTrashSelection(TrashEntry entry) {
    setState(() {
      _selectedFolders.clear();
      if (!_selectedPaths.add(entry.selectionKey)) {
        _selectedPaths.remove(entry.selectionKey);
      }
    });
  }

  void _clearSelection() {
    if (_selectedPaths.isNotEmpty) setState(_selectedPaths.clear);
  }

  Future<void> _toggleSelectedFavorites() async {
    final selectedFavorites = _selectedPaths.map(_normalizePath).toSet();
    final previousStates = {
      for (final path in selectedFavorites) path: _favorites.contains(path),
    };
    final allFavorited =
        selectedFavorites.isNotEmpty &&
        selectedFavorites.every(_favorites.contains);
    setState(() {
      for (final path in selectedFavorites) {
        if (allFavorited) {
          _favorites.remove(path);
        } else {
          _favorites.add(path);
        }
      }
    });
    await _persistFavorites();
    _showUndoableMessage(
      allFavorited ? 'Removed from Favorites' : 'Added to Favorites',
      () => _undoFavoriteStates(previousStates),
    );
  }

  Future<void> _toggleFavorite(MediaAsset asset) async {
    final path = _normalizePath(asset.path);
    final wasFavorited = _favorites.contains(path);
    setState(() {
      if (wasFavorited) {
        _favorites.remove(path);
      } else {
        _favorites.add(path);
      }
    });
    await _persistFavorites();
    _showUndoableMessage(
      wasFavorited ? 'Removed from Favorites' : 'Added to Favorites',
      () => _undoFavoriteStates({path: wasFavorited}),
    );
  }

  Future<void> _undoFavoriteStates(Map<String, bool> previousStates) async {
    setState(() {
      for (final entry in previousStates.entries) {
        if (entry.value) {
          _favorites.add(entry.key);
        } else {
          _favorites.remove(entry.key);
        }
      }
    });
    await _persistFavorites();
  }

  String _normalizePath(String path) => p.normalize(p.absolute(path));

  bool _isWithinPath(String parent, String path) =>
      p.equals(parent, path) || p.isWithin(parent, path);

  String _folderPath(String folder) {
    final root = _root!;
    return folder == 'Root folder' ? root : p.join(root, folder);
  }

  bool get _hasMutableFolderSelection =>
      _selectedFolders.isNotEmpty &&
      _selectedFolders.any((folder) => folder != 'Root folder');

  void _toggleFolderSelection(String folder) {
    setState(() {
      _selectedPaths.clear();
      if (!_selectedFolders.add(folder)) _selectedFolders.remove(folder);
    });
  }

  Future<void> _showFolderContextMenu(String folder, Offset position) async {
    setState(() {
      _selectedPaths.clear();
      if (!_selectedFolders.contains(folder)) {
        _selectedFolders
          ..clear()
          ..add(folder);
      }
    });
    final action = await showMenu<String>(
      context: context,
      position: _menuPosition(context, position),
      items: [
        PopupMenuItem(
          value: 'rename',
          enabled: _selectedFolders.length == 1 && _hasMutableFolderSelection,
          child: const ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.edit_outlined, size: 19),
            title: Text('Rename'),
          ),
        ),
        PopupMenuItem(
          value: 'trash-folder',
          enabled: _hasMutableFolderSelection,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.delete_outline_rounded, size: 19),
            title: const Text('Move to Trash'),
          ),
        ),
        PopupMenuItem(
          value: 'delete',
          enabled: _hasMutableFolderSelection,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              Icons.delete_outline_rounded,
              size: 19,
              color: Theme.of(context).colorScheme.error,
            ),
            title: Text(
              'Delete',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ),
      ],
    );
    if (!mounted) return;
    if (action == 'rename') {
      await _renameSelectedFolder();
    } else if (action == 'trash-folder') {
      await _trashSelectedFolders();
    } else if (action == 'delete') {
      await _deleteSelectedFolders();
    }
  }

  Future<void> _showMediaContextMenu(MediaAsset asset, Offset position) async {
    final lockedMode = _section == _GallerySection.locked;
    if (lockedMode && !_lockedUnlocked) return;
    if (!_selectedPaths.contains(asset.path)) {
      setState(() {
        _selectedPaths
          ..clear()
          ..add(asset.path);
        _selectedFolders.clear();
      });
    }
    final selectedCount = _selectedPaths.length;
    final allFavorited =
        !lockedMode &&
        selectedCount > 0 &&
        _selectedPaths.every(
          (path) => _favorites.contains(_normalizePath(path)),
        );
    final action = await showMenu<String>(
      context: context,
      position: _menuPosition(context, position),
      items: [
        if (lockedMode) ...[
          const PopupMenuItem(
            value: 'restore',
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.drive_file_move_outline),
              title: Text('Restore to Library'),
            ),
          ),
        ] else ...[
          PopupMenuItem(
            value: 'favorite',
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                allFavorited ? Icons.star_outline_rounded : Icons.star_rounded,
              ),
              title: Text(allFavorited ? 'Unfavorite' : 'Favorite'),
            ),
          ),
          const PopupMenuItem(
            value: 'move',
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.drive_file_move_outline),
              title: Text('Move'),
            ),
          ),
          const PopupMenuItem(
            value: 'chat',
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.auto_awesome_outlined),
              title: Text('Send to Gemini Chat'),
            ),
          ),
          if (selectedCount == 1)
            const PopupMenuItem(
              value: 'rename',
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.edit_outlined, size: 19),
                title: Text('Rename'),
              ),
            ),
        ],
        PopupMenuItem(
          value: 'trash',
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              Icons.delete_outline_rounded,
              size: 19,
              color: Theme.of(context).colorScheme.error,
            ),
            title: Text(
              'Move to Trash',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ),
      ],
    );
    if (!mounted) return;
    switch (action) {
      case 'favorite':
        await _toggleSelectedFavorites();
      case 'move':
        await _moveSelected();
      case 'chat':
        _sendSelectedToChat();
      case 'rename':
        await _rename(asset);
      case 'restore':
        await _restoreSelected();
      case 'trash':
        await _trashSelected();
      case null:
        return;
    }
  }

  Future<void> _renameSelectedFolder() async {
    if (_selectedFolders.length != 1 || !_hasMutableFolderSelection) return;
    final root = _root;
    if (root == null) return;
    if (_scanning || _movingMedia) {
      _showMessage('Wait for the current library operation to finish');
      return;
    }
    final label = _selectedFolders.single;
    final sourcePath = _folderPath(label);
    final oldPath = _normalizePath(sourcePath);
    final affected = _assets
        .where((asset) => _isWithinPath(oldPath, _normalizePath(asset.path)))
        .toList(growable: false);
    if (_sending ||
        affected.any((asset) => asset.path == _analysisCurrentPath)) {
      _showMessage(
        'Wait for the current AI operation on this folder to finish before renaming',
      );
      return;
    }
    final controller = TextEditingController(text: p.basename(sourcePath));
    String? dialogError;
    var saving = false;
    var folderRenamed = false;
    String? renamedPath;
    try {
      renamedPath = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, setDialogState) {
            Future<void> submit() async {
              final name = controller.text.trim();
              final validation = LocalLibrary.validateFolderName(name);
              if (validation != null) {
                setDialogState(() => dialogError = validation);
                return;
              }
              if (_scanning ||
                  _movingMedia ||
                  _sending ||
                  affected.any((asset) => asset.path == _analysisCurrentPath)) {
                setDialogState(
                  () => dialogError =
                      'Wait for the current library or AI operation to finish',
                );
                return;
              }
              setDialogState(() {
                saving = true;
                dialogError = null;
              });
              _movingMedia = true;
              try {
                final path = await _library.renameFolder(
                  root,
                  sourcePath,
                  name,
                );
                folderRenamed = true;
                if (dialogContext.mounted) {
                  Navigator.of(dialogContext).pop(path);
                }
              } catch (error) {
                _movingMedia = false;
                if (dialogContext.mounted) {
                  setDialogState(() => dialogError = error.toString());
                }
                _showError('Could not rename folder: $error');
              } finally {
                if (!folderRenamed) _movingMedia = false;
                if (dialogContext.mounted) {
                  setDialogState(() => saving = false);
                }
              }
            }

            return AlertDialog(
              title: const Text('Rename folder'),
              content: SizedBox(
                width: 380,
                child: TextField(
                  controller: controller,
                  autofocus: true,
                  enabled: !saving,
                  decoration: InputDecoration(
                    labelText: 'Folder name',
                    errorText: dialogError,
                  ),
                  onChanged: (_) {
                    if (dialogError != null) {
                      setDialogState(() => dialogError = null);
                    }
                  },
                  onSubmitted: (_) => submit(),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: saving
                      ? null
                      : () => Navigator.of(dialogContext).pop(),
                  child: const Text('Cancel'),
                ),
                FilledButton.icon(
                  onPressed: saving ? null : submit,
                  icon: const Icon(Icons.edit_outlined, size: 19),
                  label: Text(saving ? 'Renaming…' : 'Rename'),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      controller.dispose();
    }
    if (renamedPath == null || !mounted) {
      _movingMedia = false;
      return;
    }
    final newPath = _normalizePath(renamedPath);
    final renamedAssets = <String, MediaAsset>{};
    final failures = <String>[];
    final oldAssetPaths = affected.map((asset) => asset.path).toSet();
    _analysisQueue.removeWhere(
      (item) => oldAssetPaths.contains(item.asset.path),
    );
    _analysisQueuedPaths.removeAll(oldAssetPaths);
    for (final asset in affected) {
      final nextPath = p.join(newPath, p.relative(asset.path, from: oldPath));
      try {
        renamedAssets[asset.path] = await MediaAsset.fromFile(
          File(nextPath),
          root: root,
        );
      } catch (error) {
        failures.add('${asset.name}: $error');
      }
      try {
        await _chatStore.replaceMediaPath(asset.path, nextPath);
      } catch (error) {
        failures.add('${asset.name} chat references: $error');
      }
      try {
        await _library.removeSemanticIndexEntries([asset.path]);
      } catch (error) {
        failures.add('${asset.name} search index: $error');
      }
    }

    final remappedSelection = _selectedPaths
        .map((path) => _remapFolderPath(path, oldPath, newPath))
        .toSet();
    final remappedFavorites = _favorites
        .map((path) => _remapFolderPath(path, oldPath, newPath))
        .toSet();
    var favoritesChanged = false;
    setState(() {
      _assets = _assets
          .map((asset) => renamedAssets[asset.path] ?? asset)
          .toList(growable: false);
      _selectedFolders.clear();
      _selectedPaths
        ..clear()
        ..addAll(remappedSelection);
      favoritesChanged =
          !_favorites.containsAll(remappedFavorites) ||
          !remappedFavorites.containsAll(_favorites);
      _favorites
        ..clear()
        ..addAll(remappedFavorites);
      for (final oldAsset in affected) {
        final replacement = renamedAssets[oldAsset.path];
        if (replacement != null) {
          _remapInMemoryMediaPath(oldAsset.path, replacement);
        }
      }
      _analyses.removeWhere((path, _) => _isWithinPath(oldPath, path));
      _analysisNotifier.value = Map.of(_analyses);
      _knownFolders = _knownFolders
          .map(
            (folder) => folder == label
                ? p.relative(newPath, from: root)
                : folder.startsWith('$label${p.separator}')
                ? '${p.relative(newPath, from: root)}${folder.substring(label.length)}'
                : folder,
          )
          .toList(growable: false);
    });
    if (favoritesChanged) await _persistFavorites();
    if (_cachedKeyCount > 0 && renamedAssets.isNotEmpty) {
      unawaited(_queueMediaAnalysis(root, renamedAssets.values.toList()));
    }
    _movingMedia = false;
    _scanQueued = false;
    await _scan();
    Future<void> undoFolderRename() =>
        _undoFolderRename(root, oldPath, newPath, affected);
    if (failures.isEmpty) {
      _showUndoableMessage('Folder renamed', undoFolderRename);
    } else {
      _showError(
        'Folder renamed, but some media references could not be updated: ${failures.join('; ')}',
      );
      _showUndoableMessage('Folder renamed', undoFolderRename);
    }
  }

  Future<void> _undoFolderRename(
    String root,
    String oldPath,
    String newPath,
    List<MediaAsset> affected,
  ) async {
    final restoredPath = _normalizePath(
      await _library.renameFolder(root, newPath, p.basename(oldPath)),
    );
    final replacements = <String, MediaAsset>{};
    final failures = <String>[];
    for (final asset in affected) {
      final currentPath = _remapFolderPath(asset.path, oldPath, newPath);
      final path = p.join(restoredPath, p.relative(asset.path, from: oldPath));
      try {
        replacements[currentPath] = await MediaAsset.fromFile(
          File(path),
          root: root,
        );
      } catch (error) {
        failures.add('${asset.name}: $error');
      }
      try {
        await _chatStore.replaceMediaPath(currentPath, path);
      } catch (error) {
        failures.add('${asset.name} chat references: $error');
      }
      try {
        await _library.removeSemanticIndexEntries([currentPath]);
      } catch (error) {
        failures.add('${asset.name} search index: $error');
      }
    }
    if (!mounted) return;
    final remappedSelection = _selectedPaths
        .map((path) => _remapFolderPath(path, newPath, restoredPath))
        .toSet();
    final remappedFavorites = _favorites
        .map((path) => _remapFolderPath(path, newPath, restoredPath))
        .toSet();
    final relativeOldFolder = p.relative(oldPath, from: root);
    final relativeRestoredFolder = p.relative(restoredPath, from: root);
    var favoritesChanged = false;
    setState(() {
      _assets = _assets
          .map((asset) => replacements[asset.path] ?? asset)
          .toList(growable: false);
      _selectedPaths
        ..clear()
        ..addAll(remappedSelection);
      favoritesChanged =
          !_favorites.containsAll(remappedFavorites) ||
          !remappedFavorites.containsAll(_favorites);
      _favorites
        ..clear()
        ..addAll(remappedFavorites);
      _knownFolders = _knownFolders
          .map(
            (folder) => folder == relativeOldFolder
                ? relativeRestoredFolder
                : folder.startsWith('$relativeOldFolder${p.separator}')
                ? '$relativeRestoredFolder${folder.substring(relativeOldFolder.length)}'
                : folder,
          )
          .toList(growable: false);
      for (final asset in affected) {
        final replacement =
            replacements[_remapFolderPath(asset.path, oldPath, newPath)];
        if (replacement != null) {
          _remapInMemoryMediaPath(
            _remapFolderPath(asset.path, oldPath, newPath),
            replacement,
          );
        }
      }
      _analyses.removeWhere((path, _) => _isWithinPath(newPath, path));
      _analysisNotifier.value = Map.of(_analyses);
    });
    if (favoritesChanged) await _persistFavorites();
    if (_cachedKeyCount > 0 && replacements.isNotEmpty) {
      unawaited(_queueMediaAnalysis(root, replacements.values.toList()));
    }
    await _scan();
    if (failures.isNotEmpty) {
      throw StateError(
        'The folder was restored, but some media references could not be updated: ${failures.join('; ')}',
      );
    }
  }

  String _remapFolderPath(String path, String oldRoot, String newRoot) {
    final normalized = _normalizePath(path);
    if (!_isWithinPath(oldRoot, normalized)) return normalized;
    if (p.equals(oldRoot, normalized)) return newRoot;
    return p.join(newRoot, p.relative(normalized, from: oldRoot));
  }

  void _remapInMemoryMediaPath(String oldPath, MediaAsset replacement) {
    for (var index = 0; index < _attachments.length; index++) {
      if (_attachments[index] == oldPath) {
        _attachments[index] = replacement.path;
      }
    }
    if (_chatContext?.path == oldPath) _chatContext = replacement;
    for (final message in _messages) {
      message.attachments = message.attachments
          .map((path) => path == oldPath ? replacement.path : path)
          .toList(growable: false);
      if (message.generated?.path == oldPath) message.generated = replacement;
    }
  }

  Future<List<String>> _syncMediaPathChanges(
    Map<String, MediaAsset> replacements, {
    bool replaceChatReferences = true,
    bool updateFavorites = true,
  }) async {
    final failures = <String>[];
    for (final entry in replacements.entries) {
      if (replaceChatReferences) {
        try {
          await _chatStore.replaceMediaPath(entry.key, entry.value.path);
        } catch (error) {
          failures.add('${p.basename(entry.key)} chat references: $error');
        }
      }
      try {
        await _library.removeSemanticIndexEntries([entry.key]);
      } catch (error) {
        failures.add('${p.basename(entry.key)} search index: $error');
      }
    }
    if (!mounted) return failures;
    var favoritesChanged = false;
    setState(() {
      _assets = _assets
          .map((asset) => replacements[asset.path] ?? asset)
          .toList(growable: false);
      _lockedAssets = _lockedAssets
          .map((asset) => replacements[asset.path] ?? asset)
          .toList(growable: false);
      for (final entry in replacements.entries) {
        final replacement = entry.value;
        if (_selectedPaths.remove(entry.key)) {
          _selectedPaths.add(replacement.path);
        }
        if (updateFavorites) {
          favoritesChanged =
              _replaceFavoritePath(entry.key, replacement.path) ||
              favoritesChanged;
        }
        _analyses.remove(entry.key);
        _remapInMemoryMediaPath(entry.key, replacement);
      }
      _analysisNotifier.value = Map.of(_analyses);
    });
    if (favoritesChanged) await _persistFavorites();
    final root = _root;
    if (root != null && _cachedKeyCount > 0) {
      final visible = replacements.values
          .where(
            (asset) => !_isWithinPath(
              _normalizePath(p.join(root, '.locked')),
              _normalizePath(asset.path),
            ),
          )
          .toList(growable: false);
      if (visible.isNotEmpty) {
        unawaited(_queueMediaAnalysis(root, visible));
      }
    }
    return failures;
  }

  Future<Map<String, MediaAsset>> _undoMoveAssets(
    String root,
    Map<String, MediaAsset> movedAssets,
  ) async {
    final returned = <String, MediaAsset>{};
    final failures = <String>[];
    final lockedRoot = _normalizePath(p.join(root, '.locked'));
    for (final entry in movedAssets.entries) {
      final oldPath = _normalizePath(entry.key);
      final currentAsset = entry.value;
      final currentPath = _normalizePath(currentAsset.path);
      final wasLocked = _isWithinPath(lockedRoot, oldPath);
      final isLocked = _isWithinPath(lockedRoot, currentPath);
      try {
        late final MediaAsset movedBack;
        if (isLocked && !wasLocked) {
          movedBack = await _library.restoreFromLockedToFolder(
            currentAsset,
            root,
            p.dirname(oldPath),
          );
        } else if (wasLocked && !isLocked) {
          movedBack = await _library.moveToLocked(currentAsset, root);
        } else {
          movedBack = await _library.moveToFolder(
            currentAsset,
            root,
            p.dirname(oldPath),
          );
        }
        returned[currentPath] = movedBack;
      } catch (error) {
        failures.add('${currentAsset.name}: $error');
      }
    }
    failures.addAll(
      await _syncMediaPathChanges(
        returned,
        replaceChatReferences: true,
        updateFavorites: true,
      ),
    );
    await _scan();
    if (_lockedUnlocked && _section == _GallerySection.locked) {
      await _refreshLockedAssets(root, session: _lockedSession);
    }
    if (failures.isNotEmpty) throw StateError(failures.join('; '));
    return returned;
  }

  Future<void> _trashSelectedFolders() async {
    final root = _root;
    if (root == null || !_hasMutableFolderSelection) return;
    if (_scanning || _movingMedia) {
      _showMessage('Wait for the current library operation to finish');
      return;
    }
    final selected = _selectedFolders
        .where((folder) => folder != 'Root folder')
        .toList(growable: false);
    final paths = <String>[];
    for (final label in selected) {
      final path = _normalizePath(_folderPath(label));
      if (!paths.any((parent) => _isWithinPath(parent, path))) paths.add(path);
    }
    final affected = _assets
        .where((asset) {
          final path = _normalizePath(asset.path);
          return paths.any((folder) => _isWithinPath(folder, path));
        })
        .toList(growable: false);
    final previousFavorites = {
      for (final asset in affected)
        _normalizePath(asset.path): _favorites.contains(
          _normalizePath(asset.path),
        ),
    };
    if (_sending ||
        affected.any((asset) => asset.path == _analysisCurrentPath)) {
      _showMessage(
        'Wait for the current AI operation on this folder to finish before moving it to Trash',
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Move ${paths.length} folder(s) to Trash?'),
        content: const Text(
          'The selected folders and all their contents will be moved to Trash.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.delete_outline_rounded, size: 19),
            label: const Text('Move to Trash'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    if (_scanning ||
        _movingMedia ||
        _sending ||
        affected.any((asset) => asset.path == _analysisCurrentPath)) {
      _showMessage('Wait for the current library or AI operation to finish');
      return;
    }

    late final Map<String, String> chatReferenceSnapshot;
    try {
      chatReferenceSnapshot = await _chatStore.captureMediaReferences(
        affected.map((asset) => asset.path),
      );
    } catch (error) {
      _showError('Could not prepare Undo for moved folders: $error');
      return;
    }
    final moved = <String>[];
    final failures = <String>[];
    _movingMedia = true;
    try {
      for (final path in paths) {
        try {
          await _library.moveFolderToTrash(root, path);
          moved.add(path);
        } catch (error) {
          failures.add('${p.basename(path)}: $error');
        }
      }
    } finally {
      _movingMedia = false;
    }
    if (!mounted) return;
    final movedAssets = affected
        .where(
          (asset) => moved.any(
            (folder) => _isWithinPath(folder, _normalizePath(asset.path)),
          ),
        )
        .toList(growable: false);
    final movedMediaPaths = movedAssets.map((asset) => asset.path).toSet();
    var favoritesChanged = false;
    setState(() {
      _assets.removeWhere((asset) => movedMediaPaths.contains(asset.path));
      _selectedPaths.removeWhere(
        (path) => moved.any((folder) => _isWithinPath(folder, path)),
      );
      _selectedFolders.clear();
      favoritesChanged = _removeFavoritePaths(movedMediaPaths);
    });
    if (favoritesChanged) await _persistFavorites();
    await _purgeDeletedMedia(movedMediaPaths);
    await _scan();
    final refreshed = await _refreshTrash();
    final movedPathSet = moved.map(_normalizePath).toSet();
    final undoEntries = _trashEntries
        .where(
          (entry) => movedPathSet.contains(_normalizePath(entry.originalPath)),
        )
        .toList(growable: false);
    final undoReady = refreshed && undoEntries.length == movedPathSet.length;
    if (failures.isNotEmpty) {
      _showError(
        'Could not move some folders to Trash: ${failures.join('; ')}',
      );
    }
    if (moved.isNotEmpty && undoReady) {
      _showUndoableMessage('Moved to Trash', () {
        return _undoMovedToTrash(
          root,
          undoEntries,
          previousFavorites,
          chatReferenceSnapshot,
        );
      });
    } else if (moved.isNotEmpty) {
      _showError(
        'Folders were moved to Trash, but Undo could not be prepared.',
      );
    }
  }

  Future<void> _deleteSelectedFolders() async {
    final root = _root;
    if (root == null || !_hasMutableFolderSelection) return;
    if (_scanning || _movingMedia) {
      _showMessage('Wait for the current library operation to finish');
      return;
    }
    final selected =
        _selectedFolders
            .where((folder) => folder != 'Root folder')
            .toList(growable: false)
          ..sort((a, b) => a.length.compareTo(b.length));
    final paths = <String>[];
    for (final label in selected) {
      final path = _normalizePath(_folderPath(label));
      if (!paths.any((parent) => _isWithinPath(parent, path))) paths.add(path);
    }
    final affected = _assets.where((asset) {
      final path = _normalizePath(asset.path);
      return paths.any((folder) => _isWithinPath(folder, path));
    });
    if (_sending ||
        affected.any((asset) => asset.path == _analysisCurrentPath)) {
      _showMessage(
        'Wait for the current AI operation on this folder to finish before deleting it',
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${paths.length} folder(s)?'),
        content: const Text(
          'Each selected folder and all of its contents will be permanently deleted.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.delete_outline_rounded, size: 19),
            label: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    if (_scanning ||
        _movingMedia ||
        _sending ||
        affected.any((asset) => asset.path == _analysisCurrentPath)) {
      _showMessage('Wait for the current library or AI operation to finish');
      return;
    }
    final deleted = <String>[];
    final failures = <String>[];
    _movingMedia = true;
    for (final path in paths) {
      try {
        await _library.deleteFolder(root, path);
        deleted.add(path);
      } catch (error) {
        failures.add('${p.basename(path)}: $error');
      }
    }
    if (!mounted || deleted.isEmpty) {
      _movingMedia = false;
      if (failures.isNotEmpty) {
        _showError('Could not delete selected folders: ${failures.join('; ')}');
      }
      return;
    }
    final removedPaths = <String>{
      for (final asset in _assets)
        if (deleted.any(
          (path) => _isWithinPath(path, _normalizePath(asset.path)),
        ))
          asset.path,
      for (final path in _favorites)
        if (deleted.any((folder) => _isWithinPath(folder, path))) path,
    };
    var favoritesChanged = false;
    setState(() {
      _assets.removeWhere((asset) => removedPaths.contains(asset.path));
      _selectedPaths.removeWhere(
        (path) => deleted.any(
          (folder) => _isWithinPath(folder, _normalizePath(path)),
        ),
      );
      favoritesChanged = _removeFavoritePaths(removedPaths);
      _selectedFolders.clear();
      _knownFolders.removeWhere((folder) {
        final path = _normalizePath(_folderPath(folder));
        return deleted.any((deletedPath) => _isWithinPath(deletedPath, path));
      });
      _forgetAiReferences(removedPaths);
    });
    if (favoritesChanged) await _persistFavorites();
    await _purgeDeletedMedia(removedPaths);
    _movingMedia = false;
    _scanQueued = false;
    await _scan();
    if (failures.isEmpty) {
      _showMessage('Folder deleted');
    } else {
      _showError(
        'Some folders were deleted, but others failed: ${failures.join('; ')}',
      );
    }
  }

  Future<void> _createFolder() async {
    final root = _root;
    if (root == null) {
      _showMessage('Choose a library folder first');
      return;
    }
    final controller = TextEditingController();
    String? dialogError;
    var creating = false;
    String? createdPath;
    try {
      createdPath = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, setDialogState) {
            Future<void> submit() async {
              final name = controller.text.trim();
              final validationError = LocalLibrary.validateFolderName(name);
              if (validationError != null) {
                setDialogState(() => dialogError = validationError);
                return;
              }
              setDialogState(() {
                creating = true;
                dialogError = null;
              });
              try {
                final path = await _library.createFolder(root, name);
                if (dialogContext.mounted) {
                  Navigator.of(dialogContext).pop(path);
                }
              } catch (error) {
                if (dialogContext.mounted) {
                  setDialogState(() => dialogError = error.toString());
                }
                _showError('Could not create folder: $error');
              } finally {
                if (dialogContext.mounted) {
                  setDialogState(() => creating = false);
                }
              }
            }

            return AlertDialog(
              title: const Text('Create folder'),
              content: SizedBox(
                width: 380,
                child: TextField(
                  controller: controller,
                  autofocus: true,
                  enabled: !creating,
                  decoration: InputDecoration(
                    labelText: 'Folder name',
                    errorText: dialogError,
                  ),
                  onChanged: (_) {
                    if (dialogError != null) {
                      setDialogState(() => dialogError = null);
                    }
                  },
                  onSubmitted: (_) => submit(),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: creating
                      ? null
                      : () => Navigator.of(dialogContext).pop(),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: creating ? null : submit,
                  child: Text(creating ? 'Creating…' : 'Create'),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      controller.dispose();
    }
    if (createdPath == null || !mounted) return;
    final createdFolderPath = createdPath;
    _showUndoableMessage('Folder created', () async {
      await _library.deleteEmptyFolder(root, createdFolderPath);
      if (_selectedFolderPath == createdFolderPath) {
        setState(() => _selectedFolderPath = null);
      }
      await _scan();
    });
    await _scan();
  }

  bool _removeFavoritePaths(Iterable<String> paths) {
    final previousCount = _favorites.length;
    _favorites.removeAll(paths.map(_normalizePath));
    return _favorites.length != previousCount;
  }

  bool _replaceFavoritePath(String oldPath, String newPath) {
    if (!_favorites.remove(_normalizePath(oldPath))) return false;
    _favorites.add(_normalizePath(newPath));
    return true;
  }

  Future<void> _persistFavorites() {
    final paths = _favorites.toList()..sort();
    final write = _favoritesSaveQueue.then((_) async {
      try {
        await _library.saveFavoritePaths(paths);
      } catch (error) {
        _showError('Could not save Favorites: $error');
      }
    });
    _favoritesSaveQueue = write;
    return write;
  }

  void _sendSelectedToChat() {
    if (_section == _GallerySection.locked || _selectedPaths.isEmpty) return;
    setState(() {
      _attachments
        ..clear()
        ..addAll(_selectedPaths);
      _selectedPaths.clear();
    });
    _openChat();
  }

  Future<void> _moveSelected() async {
    final root = _root;
    final selected = _assets
        .where((asset) => _selectedPaths.contains(asset.path))
        .toList(growable: false);
    if (root == null || selected.isEmpty) return;
    if (_movingMedia ||
        _sending ||
        _scanning ||
        selected.any((asset) => asset.path == _analysisCurrentPath)) {
      _showMessage(
        'Wait for the current move, AI operation, or library scan to finish',
      );
      return;
    }

    final rootPath = p.normalize(p.absolute(root));
    final folders = _knownFolders.isEmpty
        ? const ['Root folder']
        : _knownFolders;
    final destinations = folders
        .map<_MoveDestination>((folder) {
          final path = folder == 'Root folder'
              ? rootPath
              : p.join(rootPath, folder);
          return (path: path, label: folder, isLocked: false);
        })
        .toList(growable: false);
    final currentFolders = selected
        .map((asset) => p.dirname(asset.path))
        .toSet();
    final initialDestination = destinations.firstWhere(
      (destination) => !selected.every(
        (asset) => p.equals(p.dirname(asset.path), destination.path!),
      ),
      orElse: () => destinations.first,
    );
    final _MoveDestination lockedDestination = (
      path: null,
      label: 'Locked Folder',
      isLocked: true,
    );
    final destination = await showDialog<_MoveDestination>(
      context: context,
      builder: (context) {
        _MoveDestination choice = initialDestination;
        return StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('Move media'),
            content: SizedBox(
              width: 480,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 420),
                child: RadioGroup<_MoveDestination>(
                  groupValue: choice,
                  onChanged: (value) => setDialogState(() {
                    if (value != null) choice = value;
                  }),
                  child: ListView(
                    primary: false,
                    shrinkWrap: true,
                    children: [
                      for (final folder in destinations)
                        RadioListTile<_MoveDestination>(
                          value: folder,
                          secondary: const Icon(Icons.folder_outlined),
                          title: Text(folder.label),
                          subtitle: currentFolders.contains(folder.path)
                              ? Text(
                                  '${selected.where((asset) => p.equals(p.dirname(asset.path), folder.path!)).length} selected item(s) already here',
                                )
                              : null,
                        ),
                      const Divider(),
                      RadioListTile<_MoveDestination>(
                        value: lockedDestination,
                        secondary: const Icon(Icons.lock_outline_rounded),
                        title: const Text('Locked Folder'),
                        subtitle: const Text(
                          'Hidden from the library and excluded from AI analysis, search, and chat',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, choice),
                child: const Text('Move'),
              ),
            ],
          ),
        );
      },
    );
    if (destination == null || !mounted) return;
    if (_movingMedia ||
        _sending ||
        _scanning ||
        selected.any((asset) => asset.path == _analysisCurrentPath)) {
      _showMessage(
        'Wait for the current move, AI operation, or library scan to finish',
      );
      return;
    }
    if (destination.isLocked) {
      await _moveToLocked(selected, alreadyConfirmed: true);
      return;
    }
    await _moveSelectedToFolder(
      root,
      selected,
      destination.path!,
      destination.label,
    );
  }

  Future<void> _moveSelectedToFolder(
    String root,
    List<MediaAsset> selected,
    String destinationPath,
    String destinationLabel,
  ) async {
    final movedAssets = <String, MediaAsset>{};
    _movingMedia = true;
    try {
      final sourcePaths = selected.map((asset) => asset.path).toSet();
      _analysisQueue.removeWhere(
        (item) => sourcePaths.contains(item.asset.path),
      );
      _analysisQueuedPaths.removeAll(sourcePaths);
      final failedAssets = <MediaAsset>[];
      final failures = <String>[];
      for (final asset in selected) {
        try {
          final moved = await _library.moveToFolder(
            asset,
            root,
            destinationPath,
          );
          if (moved.path != asset.path) movedAssets[asset.path] = moved;
        } catch (error) {
          failures.add('${asset.name}: $error');
          failedAssets.add(asset);
        }
      }

      for (final entry in movedAssets.entries) {
        try {
          await _chatStore.replaceMediaPath(entry.key, entry.value.path);
        } catch (error) {
          failures.add('${p.basename(entry.key)} chat references: $error');
        }
        try {
          await _library.removeSemanticIndexEntries([entry.key]);
        } catch (error) {
          failures.add('${p.basename(entry.key)} search index: $error');
        }
      }

      if (!mounted) return;
      var favoritesChanged = false;
      setState(() {
        _assets = _assets
            .map((asset) => movedAssets[asset.path] ?? asset)
            .toList(growable: false);
        for (final entry in movedAssets.entries) {
          final moved = entry.value;
          _selectedPaths
            ..remove(entry.key)
            ..add(moved.path);
          favoritesChanged =
              _replaceFavoritePath(entry.key, moved.path) || favoritesChanged;
          _analyses.remove(entry.key);
          if (_chatContext?.path == entry.key) _chatContext = moved;
          for (var index = 0; index < _attachments.length; index++) {
            if (_attachments[index] == entry.key) {
              _attachments[index] = moved.path;
            }
          }
          for (final message in _messages) {
            message.attachments = message.attachments
                .map((path) => path == entry.key ? moved.path : path)
                .toList(growable: false);
            if (message.generated?.path == entry.key) {
              message.generated = moved;
            }
          }
        }
        _analysisNotifier.value = Map.of(_analyses);
      });
      if (favoritesChanged) await _persistFavorites();
      if (_cachedKeyCount > 0) {
        unawaited(_queueMediaAnalysis(root, movedAssets.values.toList()));
        unawaited(_queueMediaAnalysis(root, failedAssets));
      }

      final movedCount = movedAssets.length;
      final successMessage = movedCount == 1
          ? 'Moved to $destinationLabel'
          : 'Moved $movedCount items to $destinationLabel';
      Future<void> undoMove() async {
        final returnedAssets = <String, MediaAsset>{};
        final undoFailures = <String>[];
        for (final entry in movedAssets.entries) {
          try {
            returnedAssets[entry.value.path] = await _library.moveToFolder(
              entry.value,
              root,
              p.dirname(entry.key),
            );
          } catch (error) {
            undoFailures.add('${entry.value.name}: $error');
          }
        }
        final syncFailures = await _syncMediaPathChanges(returnedAssets);
        undoFailures.addAll(syncFailures);
        await _scan();
        if (undoFailures.isNotEmpty) {
          throw StateError(undoFailures.join('; '));
        }
      }

      if (failures.isNotEmpty) {
        _showError(
          '${movedCount > 0 ? '$successMessage; ' : 'Could not move items to $destinationLabel; '}'
          '${failures.join('; ')}',
        );
        if (movedCount > 0) {
          _showUndoableMessage(successMessage, undoMove);
        }
      } else if (movedCount == 0) {
        _showMessage('Items are already in $destinationLabel');
      } else {
        _showUndoableMessage(successMessage, undoMove);
      }
    } finally {
      _movingMedia = false;
      if (mounted && (_scanQueued || movedAssets.isNotEmpty)) {
        _scanQueued = false;
        unawaited(_scan());
      }
    }
  }

  Future<void> _trashSelected() async {
    final root = _root;
    if (root == null) return;
    final lockedMode = _section == _GallerySection.locked;
    final sourceAssets = lockedMode ? _lockedAssets : _assets;
    final selected = sourceAssets
        .where((asset) => _selectedPaths.contains(asset.path))
        .toList(growable: false);
    if (selected.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Move selected items to Trash?'),
        content: Text(
          '${selected.length} item(s) will be moved to the desktop Trash.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.delete_outline_rounded, size: 19),
            label: const Text('Move to Trash'),
          ),
        ],
      ),
    );
    if (confirmed != true || (lockedMode && !_lockedUnlocked)) return;
    final previousFavorites = {
      for (final asset in selected)
        _normalizePath(asset.path): _favorites.contains(
          _normalizePath(asset.path),
        ),
    };
    late final Map<String, String> chatReferenceSnapshot;
    try {
      chatReferenceSnapshot = await _chatStore.captureMediaReferences(
        selected.map((asset) => asset.path),
      );
    } catch (error) {
      _showError('Could not prepare Undo for moved media: $error');
      return;
    }
    final trashed = <String>{};
    final failures = <String>[];
    for (final asset in selected) {
      try {
        await _library.moveToTrash(asset);
        trashed.add(asset.path);
      } catch (error) {
        failures.add('${asset.name}: $error');
      }
    }
    if (!mounted) return;
    var favoritesChanged = false;
    setState(() {
      if (lockedMode) {
        _lockedAssets.removeWhere((asset) => trashed.contains(asset.path));
      } else {
        _assets.removeWhere((asset) => trashed.contains(asset.path));
      }
      favoritesChanged = _removeFavoritePaths(trashed);
      _selectedPaths.removeAll(trashed);
    });
    if (favoritesChanged) await _persistFavorites();
    final cachesPurged = await _purgeDeletedMedia(trashed.toSet());
    List<TrashEntry> undoEntries = [];
    if (trashed.isNotEmpty) {
      try {
        final currentTrash = await _library.listTrash(
          root,
          includeLocked: lockedMode,
        );
        final trashedPaths = trashed.map(_normalizePath).toSet();
        undoEntries = currentTrash
            .where(
              (entry) =>
                  trashedPaths.contains(_normalizePath(entry.originalPath)),
            )
            .toList(growable: false);
      } catch (error) {
        _showError('Could not prepare Undo for moved media: $error');
      }
    }
    if (failures.isNotEmpty) {
      _showError('Could not move some items to Trash: ${failures.join('; ')}');
    }
    if (trashed.isNotEmpty && undoEntries.length == trashed.length) {
      _showUndoableMessage('Media deleted', () {
        return _undoMovedToTrash(
          root,
          undoEntries,
          previousFavorites,
          chatReferenceSnapshot,
        );
      });
    } else if (trashed.isNotEmpty && cachesPurged) {
      _showMessage('Media deleted');
    }
  }

  Future<void> _permanentlyDeleteSelectedTrash() async {
    final root = _root;
    final selected = _trashEntries
        .where((entry) => _selectedPaths.contains(entry.selectionKey))
        .toList(growable: false);
    if (root == null || selected.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Permanently delete ${selected.length} item(s)?'),
        content: const Text(
          'Selected items and all folder contents will be permanently deleted.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.delete_forever_rounded, size: 19),
            label: const Text('Delete permanently'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    final deleted = <TrashEntry>[];
    final failures = <String>[];
    for (final entry in selected) {
      try {
        await _library.deleteTrashEntry(entry, root);
        deleted.add(entry);
      } catch (error) {
        failures.add('${entry.name}: $error');
      }
    }
    if (!mounted) return;
    final deletedKeys = deleted.map((entry) => entry.selectionKey).toSet();
    final mediaPaths = deleted
        .expand((entry) => entry.originalMediaPaths)
        .toSet();
    var favoritesChanged = false;
    setState(() {
      _trashEntries.removeWhere(
        (entry) => deletedKeys.contains(entry.selectionKey),
      );
      _selectedPaths.removeAll(deletedKeys);
      favoritesChanged = _removeFavoritePaths(mediaPaths);
    });
    if (favoritesChanged) await _persistFavorites();
    final cachesPurged = await _purgeDeletedMedia(mediaPaths);
    final refreshed = await _refreshTrash();
    if (failures.isNotEmpty) {
      _showError(
        'Could not permanently delete some Trash items: ${failures.join('; ')}',
      );
    } else if (deleted.isNotEmpty && cachesPurged && refreshed) {
      _showMessage('Permanently deleted');
    }
  }

  Future<void> _restoreSelectedTrash() async {
    final root = _root;
    final selected = _trashEntries
        .where((entry) => _selectedPaths.contains(entry.selectionKey))
        .toList(growable: false);
    if (root == null || selected.isEmpty) return;
    final restored = <TrashEntry>[];
    final failures = <String>[];
    for (final entry in selected) {
      try {
        await _library.restoreTrashEntry(entry, root);
        restored.add(entry);
      } catch (error) {
        failures.add('${entry.name}: $error');
      }
    }
    if (!mounted) return;
    final restoredKeys = restored.map((entry) => entry.selectionKey).toSet();
    setState(() {
      _trashEntries.removeWhere(
        (entry) => restoredKeys.contains(entry.selectionKey),
      );
      _selectedPaths.removeAll(restoredKeys);
    });
    await _scan();
    final refreshed = await _refreshTrash();
    if (failures.isNotEmpty) {
      _showError('Could not restore some Trash items: ${failures.join('; ')}');
    } else if (restored.isNotEmpty && refreshed) {
      _showMessage('Restored to original location');
    }
  }

  Future<void> _moveToLocked(
    Iterable<MediaAsset> items, {
    bool alreadyConfirmed = false,
  }) async {
    final root = _root;
    final selected = items.toList(growable: false);
    if (root == null || selected.isEmpty) return;
    if (_movingMedia ||
        _sending ||
        _scanning ||
        selected.any((asset) => asset.path == _analysisCurrentPath)) {
      _showMessage(
        'Wait for the current move, AI operation, or library scan to finish before locking media',
      );
      return;
    }
    if (!alreadyConfirmed) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Move ${selected.length} item(s) to Locked?'),
          content: const Text(
            'Locked items are hidden from the library and excluded from AI '
            'analysis, search, and chat attachments.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Move to Locked'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    if (_movingMedia ||
        _sending ||
        _scanning ||
        selected.any((asset) => asset.path == _analysisCurrentPath)) {
      _showMessage(
        'Wait for the current move, AI operation, or library scan to finish before locking media',
      );
      return;
    }

    late final Map<String, String> chatReferenceSnapshot;
    try {
      chatReferenceSnapshot = await _chatStore.captureMediaReferences(
        selected.map((asset) => asset.path),
      );
    } catch (error) {
      _showError('Could not prepare Undo for Locked Folder move: $error');
      return;
    }
    final sourcePaths = selected.map((asset) => asset.path).toSet();
    _lockedAnalysisPaths.addAll(sourcePaths);
    _analysisQueue.removeWhere((item) => sourcePaths.contains(item.asset.path));
    _analysisQueuedPaths.removeAll(sourcePaths);
    final movedPaths = <String>{};
    final movedAssets = <String, MediaAsset>{};
    final purgedPaths = <String>{};
    final failures = <String>[];
    _movingMedia = true;
    try {
      for (final asset in selected) {
        try {
          await _chatStore.removeMediaReferences([asset.path]);
          purgedPaths.add(asset.path);
          await _library.removeSemanticIndexEntries([asset.path]);
          final moved = await _library.moveToLocked(asset, root);
          movedPaths.add(asset.path);
          movedAssets[asset.path] = moved;
        } catch (error) {
          if (!movedPaths.contains(asset.path)) {
            _lockedAnalysisPaths.remove(asset.path);
          }
          failures.add('${asset.name}: $error');
        }
      }

      if (purgedPaths.isNotEmpty && mounted) {
        var favoritesChanged = false;
        setState(() {
          _assets.removeWhere((asset) => movedPaths.contains(asset.path));
          _selectedPaths.removeAll(movedPaths);
          for (final oldPath in movedPaths) {
            final moved = movedAssets[oldPath];
            if (moved != null) {
              favoritesChanged =
                  _replaceFavoritePath(oldPath, moved.path) || favoritesChanged;
            }
          }
          _forgetAiReferences(purgedPaths);
        });
        if (favoritesChanged) await _persistFavorites();
      }
      if (purgedPaths.difference(movedPaths).isNotEmpty &&
          _cachedKeyCount > 0) {
        unawaited(_queueMediaAnalysis(root, _assets));
      }
      if (!mounted) return;
      if (failures.isNotEmpty) {
        _showError('Could not lock some items: ${failures.join('; ')}');
      }
      if (movedPaths.isNotEmpty) {
        final successfulMoves = {
          for (final path in movedPaths) path: movedAssets[path]!,
        };
        _showUndoableMessage('Moved to Locked Folder', () async {
          final restored = await _undoMoveAssets(root, successfulMoves);
          await _chatStore.restoreMediaReferences(chatReferenceSnapshot);
          for (final entry in successfulMoves.entries) {
            final returned = restored[entry.value.path];
            if (returned != null && returned.path != entry.key) {
              await _chatStore.replaceMediaPath(entry.key, returned.path);
            }
          }
        });
      }
    } finally {
      _movingMedia = false;
      if (mounted && (_scanQueued || movedPaths.isNotEmpty)) {
        _scanQueued = false;
        unawaited(_scan());
      }
    }
  }

  void _forgetAiReferences(Set<String> paths) {
    _analysisQueue.removeWhere((item) => paths.contains(item.asset.path));
    _analysisQueuedPaths.removeAll(paths);
    _analyses.removeWhere((path, _) => paths.contains(path));
    _analysisNotifier.value = Map.of(_analyses);
    _attachments.removeWhere(paths.contains);
    if (paths.contains(_chatContext?.path)) _chatContext = null;
    for (final message in _messages) {
      message.attachments = message.attachments
          .where((path) => !paths.contains(path))
          .toList(growable: false);
      if (paths.contains(message.generated?.path)) message.generated = null;
    }
  }

  Future<bool> _purgeDeletedMedia(Set<String> paths) async {
    if (paths.isEmpty) return true;
    var succeeded = true;
    try {
      await _chatStore.removeMediaReferences(paths);
    } catch (error) {
      succeeded = false;
      _showError(
        'Could not remove deleted media from local analysis cache: $error',
      );
    }
    try {
      await _library.removeSemanticIndexEntries(paths);
    } catch (error) {
      succeeded = false;
      _showError(
        'Could not remove deleted media from the search index: $error',
      );
    }
    if (mounted) setState(() => _forgetAiReferences(paths));
    return succeeded;
  }

  Future<void> _undoMovedToTrash(
    String root,
    List<TrashEntry> entries,
    Map<String, bool> previousFavorites,
    Map<String, String> chatReferenceSnapshot,
  ) async {
    final restored = <({TrashEntry entry, String path})>[];
    final restoredPaths = <String, String>{};
    final failures = <String>[];
    final lockedRoot = _normalizePath(p.join(root, '.locked'));
    for (final entry in entries) {
      final lockedOrigin = _isWithinPath(
        lockedRoot,
        _normalizePath(entry.originalPath),
      );
      if (lockedOrigin && !_lockedUnlocked) {
        throw StateError(
          'Unlock the Locked Folder before undoing this Trash move.',
        );
      }
      try {
        final path = await _library.restoreTrashEntry(
          entry,
          root,
          allowLocked: lockedOrigin,
        );
        restored.add((entry: entry, path: path));
        for (final media in entry.media) {
          final oldPath = _normalizePath(media.originalPath);
          final newPath = entry.isDirectory
              ? _normalizePath(
                  p.join(
                    path,
                    p.relative(media.originalPath, from: entry.originalPath),
                  ),
                )
              : _normalizePath(path);
          restoredPaths[oldPath] = newPath;
        }
      } catch (error) {
        failures.add('${entry.name}: $error');
      }
    }

    if (mounted && restored.isNotEmpty) {
      try {
        await _chatStore.restoreMediaReferences(chatReferenceSnapshot);
        for (final entry in restoredPaths.entries) {
          if (entry.key != entry.value) {
            await _chatStore.replaceMediaPath(entry.key, entry.value);
          }
        }
      } catch (error) {
        failures.add('Chat references: $error');
      }
      var favoritesChanged = false;
      setState(() {
        for (final item in restored) {
          for (final media in item.entry.media) {
            final originalPath = _normalizePath(media.originalPath);
            final restoredMediaPath = item.entry.isDirectory
                ? _normalizePath(
                    p.join(
                      item.path,
                      p.relative(
                        media.originalPath,
                        from: item.entry.originalPath,
                      ),
                    ),
                  )
                : _normalizePath(item.path);
            if (previousFavorites[originalPath] == true) {
              _favorites.add(restoredMediaPath);
              favoritesChanged = true;
            }
            for (var index = 0; index < _attachments.length; index++) {
              if (_normalizePath(_attachments[index]) == originalPath) {
                _attachments[index] = restoredMediaPath;
              }
            }
            if (_chatContext?.path != null &&
                _normalizePath(_chatContext!.path) == originalPath) {
              _chatContext = _remapAssetPath(media.asset, restoredMediaPath);
            }
          }
          _selectedPaths.remove(item.entry.selectionKey);
        }
        for (final message in _messages) {
          message.attachments = message.attachments
              .map((path) => restoredPaths[_normalizePath(path)] ?? path)
              .toList(growable: false);
          final generatedPath = message.generated?.path;
          if (generatedPath != null &&
              restoredPaths.containsKey(_normalizePath(generatedPath))) {
            message.generated = _remapAssetPath(
              message.generated!,
              restoredPaths[_normalizePath(generatedPath)]!,
            );
          }
        }
      });
      if (favoritesChanged) await _persistFavorites();
      await _scan();
      if (_lockedUnlocked && _section == _GallerySection.locked) {
        await _refreshLockedAssets(root, session: _lockedSession);
      }
      await _refreshTrash();
    }
    if (failures.isNotEmpty) throw StateError(failures.join('; '));
    if (restored.isEmpty) throw StateError('No Trash items could be restored.');
  }

  Future<void> _restoreSelected() async {
    final root = _root;
    final selected = _lockedAssets
        .where((asset) => _selectedPaths.contains(asset.path))
        .toList(growable: false);
    if (root == null || selected.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Restore ${selected.length} item(s)?'),
        content: const Text(
          'Restored media will appear in the main library and may be analyzed '
          'by Gemini if background analysis is enabled.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Restore to Library'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final restored = <String>{};
    final restoredAssets = <String, MediaAsset>{};
    final failures = <String>[];
    for (final asset in selected) {
      try {
        final restoredAsset = await _library.restoreFromLocked(asset, root);
        restored.add(asset.path);
        restoredAssets[asset.path] = restoredAsset;
      } catch (error) {
        failures.add('${asset.name}: $error');
      }
    }
    if (!mounted) return;
    var favoritesChanged = false;
    setState(() {
      _lockedAssets.removeWhere((asset) => restored.contains(asset.path));
      _selectedPaths.removeAll(restored);
      for (final path in restored) {
        final restoredAsset = restoredAssets[path];
        if (restoredAsset != null) {
          favoritesChanged =
              _replaceFavoritePath(path, restoredAsset.path) ||
              favoritesChanged;
        }
      }
    });
    if (favoritesChanged) await _persistFavorites();
    if (failures.isNotEmpty) {
      _showError('Could not restore some items: ${failures.join('; ')}');
    }
    if (restored.isNotEmpty) {
      await _scan();
      final restoredMapping = {
        for (final path in restored) path: restoredAssets[path]!,
      };
      _showUndoableMessage('Restored to Library', () {
        return _undoMoveAssets(root, restoredMapping);
      });
    }
  }

  Future<void> _rename(MediaAsset asset) async {
    final controller = TextEditingController(text: asset.name);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename media'),
        content: SizedBox(
          width: 460,
          child: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Filename'),
            onSubmitted: (value) => Navigator.pop(context, value),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(context, controller.text),
            icon: const Icon(Icons.edit_outlined, size: 19),
            label: const Text('Rename'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || _root == null) return;
    try {
      final renamed = await _library.rename(asset, name, _root!);
      final failures = await _syncMediaPathChanges({asset.path: renamed});
      if (failures.isNotEmpty) {
        _showError(
          'Media renamed, but some references failed: ${failures.join('; ')}',
        );
      }
      _showUndoableMessage('Media renamed', () async {
        final reversed = await _library.rename(renamed, asset.name, _root!);
        final failures = await _syncMediaPathChanges({renamed.path: reversed});
        await _scan();
        if (failures.isNotEmpty) throw StateError(failures.join('; '));
      });
    } catch (error) {
      _showError('Could not rename media: $error');
    }
  }

  Future<void> _trash(MediaAsset asset, {bool lockedMode = false}) async {
    final root = _root;
    if (root == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Move to Trash?'),
        content: Text('“${asset.name}” will be moved to the desktop Trash.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.delete_outline_rounded, size: 19),
            label: const Text('Move to Trash'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      final favoriteBefore = _favorites.contains(_normalizePath(asset.path));
      final chatSnapshot = await _chatStore.captureMediaReferences([
        asset.path,
      ]);
      await _library.moveToTrash(asset);
      var favoriteRemoved = false;
      setState(() {
        if (lockedMode) {
          _lockedAssets.removeWhere((item) => item.path == asset.path);
        } else {
          _assets.removeWhere((item) => item.path == asset.path);
        }
        favoriteRemoved = _removeFavoritePaths([asset.path]);
        _selectedPaths.remove(asset.path);
      });
      if (favoriteRemoved) await _persistFavorites();
      await _purgeDeletedMedia({asset.path});
      final entries = await _library.listTrash(root, includeLocked: lockedMode);
      final entry = entries.cast<TrashEntry?>().firstWhere(
        (item) =>
            item != null &&
            _normalizePath(item.originalPath) == _normalizePath(asset.path),
        orElse: () => null,
      );
      if (entry == null) {
        _showError('Media was moved to Trash, but Undo could not be prepared.');
      } else {
        _showUndoableMessage('Media deleted', () {
          return _undoMovedToTrash(
            root,
            [entry],
            {_normalizePath(asset.path): favoriteBefore},
            chatSnapshot,
          );
        });
      }
    } catch (error) {
      _showError('Could not move media to Trash: $error');
    }
  }

  Future<void> _attachFiles() async {
    try {
      final selected = await showDialog<List<String>>(
        context: context,
        builder: (context) => _MediaPickerDialog(
          assets: _assets,
          initiallySelected: _attachments,
        ),
      );
      if (selected == null || !mounted) return;
      setState(() {
        _attachments
          ..clear()
          ..addAll(selected.take(5));
      });
    } catch (error) {
      _showError('Could not attach media: $error');
    }
  }

  Future<void> _sendChat() async {
    await _loadChatHistory();
    final prompt = _chatController.text.trim();
    if (prompt.isEmpty || _sending) return;
    late final List<String> keys;
    try {
      keys = await _library.readApiKeys();
    } catch (error) {
      _showError('Could not read Gemini settings: $error');
      return;
    }
    if (keys.isEmpty) {
      _showMessage('Add a Gemini API key in Settings to use chat.');
      await _openSettings();
      return;
    }
    late final List<ChatRecord> persistedHistory;
    try {
      persistedHistory = await _chatStore.loadMessages();
    } catch (error) {
      _showError('Could not read local chat history: $error');
      return;
    }
    final outgoingAttachments = List<String>.of(_attachments);
    final userMessage = _ChatMessage.user(
      prompt,
      attachments: outgoingAttachments,
    );
    final selectedContext = _chatContext;
    setState(() {
      _messages.add(userMessage);
      _attachments.clear();
      _chatController.clear();
      _sending = true;
    });
    try {
      final saved = await _chatStore.addMessage(
        role: 'user',
        content: prompt,
        mediaPaths: outgoingAttachments,
      );
      userMessage.id = saved.id;
    } catch (error) {
      _showError('Could not save your chat message locally: $error');
    }
    _scrollChatToEnd();
    try {
      final relevantHistory = await _gemini.retrieveRelevantChatHistory(
        prompt,
        persistedHistory,
      );
      final creatingImage = RegExp(
        r'\b(create|generate|draw|make|edit|render|image|picture|photo|photorealistic|realistic|buat|bikin|gambar|lukis|foto|potret)\b',
        caseSensitive: false,
      ).hasMatch(prompt);
      final ragAssets = await _gemini.retrieveRelevantAssets(
        prompt,
        _assets,
        preferPhotorealisticReferences: creatingImage,
      );
      final reply = await _gemini.chat(
        prompt: prompt,
        history: relevantHistory,
        attachmentPaths: outgoingAttachments,
        selectedAsset: selectedContext,
        root: _root,
        ragAssets: ragAssets,
      );
      if (!mounted) return;
      final assistantMessage = _ChatMessage.model(
        reply.text,
        action: reply.action,
        generated: reply.generated,
      );
      try {
        final saved = await _chatStore.addMessage(
          role: 'model',
          content: reply.text,
          generated: reply.generated,
        );
        assistantMessage.id = saved.id;
      } catch (error) {
        _showError('Could not save Gemini response locally: $error');
      }
      setState(() {
        _messages.add(assistantMessage);
        if (reply.generated != null) _assets.insert(0, reply.generated!);
        if (reply.action != null) _chatContext = reply.action!.asset;
      });
      _scrollChatToEnd();
    } catch (error) {
      if (!mounted) return;
      setState(() => _messages.add(_ChatMessage.model('Gemini error: $error')));
      _showError('Gemini request failed: $error');
      _scrollChatToEnd();
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _applyAiAction(PendingMediaAction action) async {
    try {
      var favoritesChanged = false;
      if (action.trash) {
        final root = _root;
        if (root == null) throw StateError('Choose a library folder first.');
        final favoriteBefore = _favorites.contains(
          _normalizePath(action.asset.path),
        );
        final chatSnapshot = await _chatStore.captureMediaReferences([
          action.asset.path,
        ]);
        await _library.moveToTrash(action.asset);
        setState(() {
          _assets.removeWhere((item) => item.path == action.asset.path);
          favoritesChanged = _removeFavoritePaths([action.asset.path]);
          _selectedPaths.remove(action.asset.path);
        });
        await _purgeDeletedMedia({action.asset.path});
        final entries = await _library.listTrash(root);
        final entry = entries.cast<TrashEntry?>().firstWhere(
          (item) =>
              item != null &&
              _normalizePath(item.originalPath) ==
                  _normalizePath(action.asset.path),
          orElse: () => null,
        );
        if (entry == null) {
          throw StateError('Trash metadata could not be found for Undo.');
        }
        _showUndoableMessage('Media deleted', () {
          return _undoMovedToTrash(
            root,
            [entry],
            {_normalizePath(action.asset.path): favoriteBefore},
            chatSnapshot,
          );
        });
      } else {
        final root = _root;
        if (root == null) throw StateError('Choose a library folder first.');
        final renamed = await _library.rename(
          action.asset,
          action.newName!,
          root,
        );
        final failures = await _syncMediaPathChanges({
          action.asset.path: renamed,
        });
        if (failures.isNotEmpty) {
          _showError(
            'Media renamed, but some references failed: ${failures.join('; ')}',
          );
        }
        _showUndoableMessage('Media renamed', () async {
          final reversed = await _library.rename(
            renamed,
            action.asset.name,
            root,
          );
          final failures = await _syncMediaPathChanges({
            renamed.path: reversed,
          });
          await _scan();
          if (failures.isNotEmpty) throw StateError(failures.join('; '));
        });
      }
      if (favoritesChanged) await _persistFavorites();
      final message = _messages.lastWhere((item) => item.action == action);
      setState(() {
        message.action = null;
        message.text = '${message.text}\nDone.';
      });
      if (message.id != null) {
        await _chatStore.updateContent(message.id!, message.text);
      }
    } catch (error) {
      _showError('Could not apply the requested change: $error');
    }
  }

  void _scrollChatToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_chatScrollController.hasClients) {
        _chatScrollController.animateTo(
          _chatScrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _showMessage(String message) {
    if (!mounted) return;
    _showToast(message, isError: false);
  }

  void _showUndoableMessage(String message, Future<void> Function() undo) {
    if (!mounted) return;
    _undoStack.add((message: message, undo: undo));
    if (_undoStack.length > 50) _undoStack.removeAt(0);
    _showToast(message, isError: false, onUndo: () => unawaited(_undoLatest()));
  }

  Future<void> _undoLatest() async {
    if (_undoStack.isEmpty) return;
    final action = _undoStack.removeLast();
    _toastTimer?.cancel();
    if (mounted) {
      setState(() {
        _toastUndoAction = null;
        _toastMessage = null;
      });
    }
    _removeToastOverlay();
    try {
      await action.undo();
      if (mounted) _showMessage('Undid ${action.message}');
    } catch (error) {
      _showError('Could not undo ${action.message}: $error');
    }
  }

  void _showError(String message) {
    if (!mounted) return;
    setState(() {
      _errorNotifications.insert(
        0,
        _ErrorNotification(message: message, timestamp: DateTime.now()),
      );
      _unreadErrorCount++;
    });
    _showToast(message, isError: true);
  }

  void _showToast(
    String message, {
    required bool isError,
    VoidCallback? onUndo,
  }) {
    final cleanMessage = message
        .trim()
        .replaceFirst(RegExp(r'\.+$'), '')
        .trim();
    _toastTimer?.cancel();
    setState(() {
      _toastMessage = cleanMessage.isEmpty
          ? 'Something went wrong'
          : cleanMessage;
      _toastCopyText = message.trim();
      _toastIsError = isError;
      _toastUndoAction = onUndo;
    });
    _showToastOverlay();
    _toastTimer = Timer(Duration(seconds: isError ? 8 : 4), () {
      if (mounted) {
        setState(() {
          _toastMessage = null;
          _toastUndoAction = null;
        });
        _removeToastOverlay();
      }
    });
  }

  void _showToastOverlay() {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    final existing = _toastOverlayEntry;
    if (existing != null) {
      existing.markNeedsBuild();
      return;
    }
    final entry = OverlayEntry(
      builder: (overlayContext) {
        final message = _toastMessage;
        if (message == null) return const SizedBox.shrink();
        return Positioned(
          left: 0,
          right: 0,
          bottom: 22,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: _CapsuleToast(
              message: message,
              copyMessage: _toastCopyText ?? message,
              isError: _toastIsError,
              onCopy: _copyErrorToClipboard,
              onUndo: _toastUndoAction,
            ),
          ),
        );
      },
    );
    _toastOverlayEntry = entry;
    overlay.insert(entry);
  }

  void _removeToastOverlay() {
    final entry = _toastOverlayEntry;
    if (entry == null) return;
    _toastOverlayEntry = null;
    entry.remove();
    entry.dispose();
  }

  void _clearErrorNotifications() {
    if (_errorNotifications.isNotEmpty || _unreadErrorCount > 0) {
      setState(() {
        _errorNotifications.clear();
        _unreadErrorCount = 0;
      });
    }
  }

  void _markErrorNotificationsRead() {
    if (_unreadErrorCount > 0) {
      setState(() => _unreadErrorCount = 0);
    }
  }

  Future<bool> _copyErrorToClipboard(String message) async {
    try {
      await Clipboard.setData(ClipboardData(text: message));
      return true;
    } on PlatformException catch (error) {
      _showError(
        'Could not copy error message: ${error.message ?? error.code}',
      );
      return false;
    } on MissingPluginException catch (error) {
      _showError('Could not copy error message: $error');
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final results = _filteredAssets;
    final selectionAssets = _section == _GallerySection.locked
        ? _lockedAssets
        : results;
    final isDark = widget.darkMode;
    final topBar = _TopBar(
      searchController: _searchController,
      searchFocus: _searchFocus,
      onSearchChanged: _onSearchChanged,
      darkMode: isDark,
      onToggleTheme: widget.onToggleTheme ?? () {},
      onAddMedia: _section == _GallerySection.folders
          ? _createFolder
          : _addMedia,
      onOpenChat: _openChat,
      onOpenLocked: _openLockedFolder,
      lockedMode: _section == _GallerySection.locked,
      lockedUnlocked: _lockedUnlocked,
      onLockFolder: _lockLockedFolder,
      errorNotifications: _errorNotifications,
      unreadErrorCount: _unreadErrorCount,
      onOpenErrorNotifications: _markErrorNotificationsRead,
      onClearErrors: _clearErrorNotifications,
      onCopyError: _copyErrorToClipboard,
      analysisRunning: _analysisRunning,
      analyzingName: _analysisCurrentName,
      failedAnalyses: _analysisFailed,
      analysisError: _analysisLastError,
      onRetryAnalysis: _retryFailedMediaAnalysis,
      selectedCount: _selectedFolders.isEmpty ? _selectedPaths.length : 0,
      folderSelectionCount:
          _section == _GallerySection.folders && _selectedFolderPath == null
          ? _selectedFolders.length
          : 0,
      canRenameSelectedFolder:
          _selectedFolders.length == 1 && _hasMutableFolderSelection,
      canDeleteSelectedFolders: _hasMutableFolderSelection,
      onClearFolderSelection: () => setState(() => _selectedFolders.clear()),
      onRenameSelectedFolder: _renameSelectedFolder,
      onDeleteSelectedFolders: _deleteSelectedFolders,
      onMoveSelectedFoldersToTrash: _trashSelectedFolders,
      trashMode: _section == _GallerySection.trash,
      onDeleteSelectedTrash: _permanentlyDeleteSelectedTrash,
      onRestoreSelectedTrash: _restoreSelectedTrash,
      onRefreshTrash: () => unawaited(_refreshTrash()),
      onSelectAll: () {
        if (_section == _GallerySection.trash) {
          _toggleSelectAllTrash();
          return;
        }
        setState(() {
          final selectionPaths = selectionAssets
              .map((asset) => asset.path)
              .toList();
          if (_selectedPaths.length == selectionPaths.length &&
              _selectedPaths.containsAll(selectionPaths)) {
            _selectedPaths.clear();
          } else {
            _selectedPaths
              ..clear()
              ..addAll(selectionPaths);
          }
        });
      },
      onClearSelection: _clearSelection,
      onFavoriteSelected: () => unawaited(_toggleSelectedFavorites()),
      onSendSelected: _sendSelectedToChat,
      onTrashSelected: _trashSelected,
      onRestoreSelected: _restoreSelected,
      onMoveSelected: _moveSelected,
    );
    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.keyK, control: true): _FocusSearch(),
        SingleActivator(LogicalKeyboardKey.keyK, meta: true): _FocusSearch(),
      },
      child: Actions(
        actions: {
          _FocusSearch: CallbackAction<_FocusSearch>(
            onInvoke: (_) {
              FocusScope.of(context).requestFocus(_searchFocus);
              return null;
            },
          ),
        },
        child: Scaffold(
          body: SafeArea(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : Stack(
                    children: [
                      DropTarget(
                        onDragEntered: (_) {
                          final canImport =
                              (_section != _GallerySection.locked ||
                                  _lockedUnlocked) &&
                              _section != _GallerySection.trash;
                          setState(() => _draggingSupportedFiles = canImport);
                        },
                        onDragExited: (_) {
                          if (_draggingSupportedFiles) {
                            setState(() => _draggingSupportedFiles = false);
                          }
                        },
                        onDragDone: (details) {
                          setState(() => _draggingSupportedFiles = false);
                          _handleDroppedFiles(
                            details.files.map((file) => file.path).toList(),
                          );
                        },
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Row(
                              children: [
                                _GalleryNavigation(
                                  section: _section,
                                  darkMode: isDark,
                                  onSelect: (section) {
                                    _lockLockedFolder();
                                    setState(() {
                                      _section = section;
                                      _selectedFolderPath = null;
                                      _selectedPaths.clear();
                                      _selectedFolders.clear();
                                      if (section == _GallerySection.trash) {
                                        _searchController.clear();
                                      }
                                    });
                                    if (section == _GallerySection.trash) {
                                      unawaited(_refreshTrash());
                                    }
                                  },
                                  onSettings: _openSettings,
                                ),
                                Expanded(
                                  child: Column(
                                    children: [
                                      topBar,
                                      Expanded(
                                        child: _root == null
                                            ? _Welcome(
                                                onChooseFolder: _chooseRoot,
                                                onAddMedia: _addMedia,
                                              )
                                            : _section == _GallerySection.locked
                                            ? _lockedUnlocked
                                                  ? _lockedAssets.isEmpty
                                                        ? _LockedEmpty(
                                                            onLock:
                                                                _lockLockedFolder,
                                                          )
                                                        : _MediaGrid(
                                                            assets:
                                                                _lockedAssets,
                                                            favorites: const {},
                                                            selectedPaths:
                                                                _selectedPaths,
                                                            lockedMode: true,
                                                            onOpen: (asset) {
                                                              if (_selectedPaths
                                                                  .isNotEmpty) {
                                                                _toggleSelection(
                                                                  asset,
                                                                );
                                                              } else {
                                                                _openViewer(
                                                                  asset,
                                                                  lockedMode:
                                                                      true,
                                                                );
                                                              }
                                                            },
                                                            onToggleFavorite: (
                                                              _,
                                                            ) {},
                                                            onToggleSelection:
                                                                _toggleSelection,
                                                            onContextMenu:
                                                                _showMediaContextMenu,
                                                          )
                                                  : _LockedGate(
                                                      needsSetup:
                                                          !_lockedPinConfigured,
                                                      onSubmit:
                                                          _unlockLockedFolder,
                                                      onResetPin:
                                                          _confirmPinReset,
                                                    )
                                            : _section == _GallerySection.trash
                                            ? _trashLoading
                                                  ? const Center(
                                                      child:
                                                          CircularProgressIndicator(),
                                                    )
                                                  : _trashEntries.isEmpty
                                                  ? _EmptyTrash(
                                                      onRefresh: () =>
                                                          unawaited(
                                                            _refreshTrash(),
                                                          ),
                                                    )
                                                  : _TrashGrid(
                                                      entries: _trashEntries,
                                                      selectedPaths:
                                                          _selectedPaths,
                                                      onToggleSelection:
                                                          _toggleTrashSelection,
                                                    )
                                            : _section ==
                                                  _GallerySection.folders
                                            ? _FolderCollections(
                                                folders: _folderGroups,
                                                selectedFolders:
                                                    _selectedFolders,
                                                onSelectFolder:
                                                    _toggleFolderSelection,
                                                onOpenFolder: (folder) {
                                                  setState(() {
                                                    _section =
                                                        _GallerySection.photos;
                                                    _selectedFolders.clear();
                                                    _selectedPaths.clear();
                                                    _selectedFolderPath =
                                                        folder == 'Root folder'
                                                        ? _root
                                                        : p.join(
                                                            _root!,
                                                            folder,
                                                          );
                                                    _searchController.clear();
                                                  });
                                                },
                                                onContextMenu:
                                                    _showFolderContextMenu,
                                              )
                                            : results.isEmpty
                                            ? _EmptyLibrary(
                                                searching: _searchController
                                                    .text
                                                    .isNotEmpty,
                                                onAddMedia: _addMedia,
                                                onRefresh: _scan,
                                              )
                                            : _MediaGrid(
                                                assets: results,
                                                favorites: _favorites,
                                                selectedPaths: _selectedPaths,
                                                onOpen: (asset) {
                                                  if (_selectedPaths
                                                      .isNotEmpty) {
                                                    _toggleSelection(asset);
                                                  } else {
                                                    _openViewer(asset);
                                                  }
                                                },
                                                onToggleFavorite: (asset) {
                                                  unawaited(
                                                    _toggleFavorite(asset),
                                                  );
                                                },
                                                onToggleSelection:
                                                    _toggleSelection,
                                                onContextMenu:
                                                    _showMediaContextMenu,
                                              ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            if (_draggingSupportedFiles)
                              Positioned.fill(
                                child: _DropZoneOverlay(
                                  label: _section == _GallerySection.locked
                                      ? 'Drop files to add to Locked Folder'
                                      : 'Drop files to add to Gallery',
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (_chatOpen)
                        Positioned(
                          right: 18,
                          bottom: 18,
                          top: 82,
                          child: _ChatPanel(
                            messages: _messages,
                            attachments: _attachments,
                            mediaAssets: _assets,
                            contextAsset: _chatContext,
                            controller: _chatController,
                            scrollController: _chatScrollController,
                            sending: _sending,
                            onClose: () => setState(() => _chatOpen = false),
                            onAttach: _attachFiles,
                            onSend: _sendChat,
                            onRemoveAttachment: (path) =>
                                setState(() => _attachments.remove(path)),
                            onClearContext: () =>
                                setState(() => _chatContext = null),
                            onConfirmAction: _applyAiAction,
                            onCancelAction: (action) => setState(() {
                              final message = _messages.lastWhere(
                                (item) => item.action == action,
                              );
                              message.action = null;
                              message.text = '${message.text}\nCancelled.';
                              if (message.id != null) {
                                _chatStore
                                    .updateContent(message.id!, message.text)
                                    .catchError((Object error) {
                                      _showError(
                                        'Could not save chat update: $error',
                                      );
                                    });
                              }
                            }),
                            onOpenGenerated: _openViewer,
                          ),
                        ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }

  final _searchFocus = FocusNode();
}

class _DropZoneOverlay extends StatelessWidget {
  const _DropZoneOverlay({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.primary;
    return IgnorePointer(
      child: ColoredBox(
        color: theme.colorScheme.scrim.withValues(alpha: .12),
        child: Center(
          child: CustomPaint(
            painter: _DashedRoundedBorderPainter(color: color),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
              decoration: BoxDecoration(
                color: theme.colorScheme.surface.withValues(alpha: .96),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.file_upload_outlined, color: color),
                  const SizedBox(width: 12),
                  Text(
                    label,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: theme.colorScheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DashedRoundedBorderPainter extends CustomPainter {
  const _DashedRoundedBorderPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..addRRect(
        RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(16)),
      );
    final paint = Paint()
      ..color = color.withValues(alpha: .75)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final metric in path.computeMetrics()) {
      for (var distance = 0.0; distance < metric.length; distance += 13) {
        canvas.drawPath(
          metric.extractPath(distance, math.min(distance + 7, metric.length)),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_DashedRoundedBorderPainter oldDelegate) =>
      oldDelegate.color != color;
}

enum _GallerySection {
  photos,
  favorites,
  videos,
  generated,
  folders,
  trash,
  locked,
}

typedef _MoveDestination = ({String? path, String label, bool isLocked});
typedef _UndoAction = ({String message, Future<void> Function() undo});

MediaAsset _remapAssetPath(MediaAsset asset, String path) => MediaAsset(
  path: path,
  name: p.basename(path),
  kind: asset.kind,
  size: asset.size,
  modifiedAt: asset.modifiedAt,
);

RelativeRect _menuPosition(BuildContext context, Offset globalPosition) {
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final localPosition = overlay.globalToLocal(globalPosition);
  return RelativeRect.fromRect(
    Rect.fromLTWH(localPosition.dx, localPosition.dy, 1, 1),
    Offset.zero & overlay.size,
  );
}

class _FocusSearch extends Intent {
  const _FocusSearch();
}

class _ChatMessage {
  _ChatMessage({
    this.id,
    required this.role,
    required this.text,
    this.attachments = const [],
    this.action,
    this.generated,
  });

  factory _ChatMessage.user(
    String text, {
    List<String> attachments = const [],
  }) => _ChatMessage(
    role: 'user',
    text: text,
    attachments: List.unmodifiable(attachments),
  );

  factory _ChatMessage.model(
    String text, {
    PendingMediaAction? action,
    MediaAsset? generated,
  }) => _ChatMessage(
    role: 'model',
    text: text,
    action: action,
    generated: generated,
  );

  factory _ChatMessage.fromRecord(ChatRecord record) => _ChatMessage(
    id: record.id,
    role: record.role,
    text: record.content,
    attachments: record.mediaPaths,
    generated: record.generated,
  );

  String? id;
  final String role;
  String text;
  List<String> attachments;
  PendingMediaAction? action;
  MediaAsset? generated;
}

class _SidebarCollapseIconPainter extends CustomPainter {
  const _SidebarCollapseIconPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(3, 3, size.width - 6, size.height - 6),
        const Radius.circular(3),
      ),
      paint,
    );
    canvas.drawLine(
      Offset(size.width * .4, 4),
      Offset(size.width * .4, size.height - 4),
      paint,
    );
    final arrow = Path()
      ..moveTo(size.width * .7, size.height * .34)
      ..lineTo(size.width * .55, size.height * .5)
      ..lineTo(size.width * .7, size.height * .66);
    canvas.drawPath(arrow, paint);
  }

  @override
  bool shouldRepaint(_SidebarCollapseIconPainter oldDelegate) =>
      oldDelegate.color != color;
}

class _GalleryNavigation extends StatefulWidget {
  const _GalleryNavigation({
    required this.section,
    required this.darkMode,
    required this.onSelect,
    required this.onSettings,
  });

  final _GallerySection section;
  final bool darkMode;
  final ValueChanged<_GallerySection> onSelect;
  final Future<void> Function() onSettings;

  @override
  State<_GalleryNavigation> createState() => _GalleryNavigationState();
}

class _GalleryNavigationState extends State<_GalleryNavigation> {
  bool _collapsed = false;
  bool _settingsOpen = false;

  @override
  Widget build(BuildContext context) {
    final width = _collapsed ? 58.0 : 196.0;
    final sidebarIconColor = Theme.of(context).colorScheme.onSurfaceVariant;
    final sidebarSurface = widget.darkMode
        ? const Color(0xFF191C20)
        : const Color(0xFFF7F8FA);
    final entries = [
      (
        section: _GallerySection.photos,
        label: 'Photos',
        icon: Icons.photo_outlined,
      ),
      (
        section: _GallerySection.favorites,
        label: 'Favorites',
        icon: Icons.favorite_border_rounded,
      ),
      (
        section: _GallerySection.videos,
        label: 'Videos',
        icon: Icons.movie_outlined,
      ),
      (
        section: _GallerySection.generated,
        label: 'Generated',
        icon: Icons.auto_awesome_outlined,
      ),
      (
        section: _GallerySection.folders,
        label: 'Folders',
        icon: Icons.folder_outlined,
      ),
      (
        section: _GallerySection.trash,
        label: 'Trash',
        icon: Icons.delete_outline_rounded,
      ),
    ];
    return AnimatedContainer(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeInOut,
      width: width,
      margin: const EdgeInsets.all(8),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: sidebarSurface,
        borderRadius: BorderRadius.circular(14),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(
              alpha: widget.darkMode ? 0.18 : 0.06,
            ),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 12, bottom: 18),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final compactHeader = _collapsed || constraints.maxWidth < 64;
                if (compactHeader) {
                  return Center(
                    child: Tooltip(
                      message: _collapsed
                          ? 'Expand sidebar'
                          : 'Collapse sidebar',
                      child: InkWell(
                        onTap: () => setState(() => _collapsed = !_collapsed),
                        borderRadius: BorderRadius.circular(12),
                        child: const SizedBox(
                          width: 40,
                          height: 40,
                          child: Center(child: FlutterLogo(size: 24)),
                        ),
                      ),
                    ),
                  );
                }
                return Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const FlutterLogo(size: 24),
                    Tooltip(
                      message: 'Collapse sidebar',
                      child: Material(
                        color: Colors.transparent,
                        borderRadius: BorderRadius.circular(12),
                        child: InkWell(
                          onTap: () => setState(() => _collapsed = true),
                          borderRadius: BorderRadius.circular(12),
                          hoverColor: Colors.transparent,
                          splashColor: Colors.transparent,
                          highlightColor: Colors.transparent,
                          focusColor: Colors.transparent,
                          child: SizedBox(
                            width: 40,
                            height: 40,
                            child: Center(
                              child: CustomPaint(
                                size: const Size(20, 20),
                                painter: _SidebarCollapseIconPainter(
                                  color: sidebarIconColor,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
          for (final entry in entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  return _buildNavigationItem(
                    label: entry.label,
                    icon: entry.icon,
                    selected: widget.section == entry.section,
                    compact: _collapsed || constraints.maxWidth < 140,
                    availableWidth: constraints.maxWidth,
                    onTap: () => widget.onSelect(entry.section),
                  );
                },
              ),
            ),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: LayoutBuilder(
              builder: (context, constraints) {
                return _buildNavigationItem(
                  label: 'Settings',
                  icon: Icons.settings_outlined,
                  selected: _settingsOpen,
                  compact: _collapsed || constraints.maxWidth < 140,
                  availableWidth: constraints.maxWidth,
                  onTap: _activateSettings,
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNavigationItem({
    required String label,
    required IconData icon,
    required bool selected,
    required bool compact,
    required double availableWidth,
    required VoidCallback onTap,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final activeSurface = widget.darkMode
        ? const Color(0xFF23272D)
        : const Color(0xFFE8EEF6);
    final activeForeground = widget.darkMode
        ? colorScheme.primary
        : const Color(0xFF365D85);
    return Center(
      child: Tooltip(
        message: compact ? label : '',
        child: SizedBox(
          width: compact ? 40 : availableWidth,
          height: compact ? 40 : 44,
          child: Material(
            color: selected ? activeSurface : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: compact ? 0 : 12),
                child: Row(
                  mainAxisAlignment: compact
                      ? MainAxisAlignment.center
                      : MainAxisAlignment.start,
                  children: [
                    Icon(
                      icon,
                      size: 20,
                      color: selected
                          ? activeForeground
                          : colorScheme.onSurfaceVariant,
                    ),
                    if (!compact) ...[
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          label,
                          style: TextStyle(
                            color: selected
                                ? activeForeground
                                : colorScheme.onSurfaceVariant,
                            fontSize: 13,
                            fontWeight: selected
                                ? FontWeight.w600
                                : FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _activateSettings() async {
    setState(() => _settingsOpen = true);
    try {
      await widget.onSettings();
    } finally {
      if (mounted) setState(() => _settingsOpen = false);
    }
  }
}

class _ErrorNotification {
  const _ErrorNotification({required this.message, required this.timestamp});

  final String message;
  final DateTime timestamp;
}

class _CopyErrorButton extends StatefulWidget {
  const _CopyErrorButton({required this.message, required this.onCopy});

  final String message;
  final Future<bool> Function(String) onCopy;

  @override
  State<_CopyErrorButton> createState() => _CopyErrorButtonState();
}

class _CopyErrorButtonState extends State<_CopyErrorButton> {
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    if (!await widget.onCopy(widget.message) || !mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: _copied ? 'Copied' : 'Copy error',
    visualDensity: VisualDensity.compact,
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 30, height: 30),
    onPressed: _copy,
    icon: Icon(_copied ? Icons.check_rounded : Icons.copy_rounded, size: 15),
  );
}

class _ErrorNotificationButton extends StatelessWidget {
  const _ErrorNotificationButton({
    required this.notifications,
    required this.unreadCount,
    required this.onOpen,
    required this.onClear,
    required this.onCopy,
  });

  final List<_ErrorNotification> notifications;
  final int unreadCount;
  final VoidCallback onOpen;
  final VoidCallback onClear;
  final Future<bool> Function(String) onCopy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return MenuAnchor(
      menuChildren: [
        SizedBox(
          width: 360,
          height: 370,
          child: _ErrorNotificationPanel(
            notifications: notifications,
            onClear: onClear,
            onCopy: onCopy,
          ),
        ),
      ],
      builder: (context, controller, child) => Stack(
        clipBehavior: Clip.none,
        children: [
          IconButton(
            tooltip: 'Error notifications',
            onPressed: () {
              if (controller.isOpen) {
                controller.close();
              } else {
                onOpen();
                controller.open();
              }
            },
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
            icon: const Icon(Icons.notifications_none_rounded, size: 20),
          ),
          if (unreadCount > 0)
            Positioned(
              top: 5,
              right: 4,
              child: Container(
                constraints: const BoxConstraints(minWidth: 9, minHeight: 9),
                padding: unreadCount > 9
                    ? const EdgeInsets.symmetric(horizontal: 4, vertical: 1)
                    : EdgeInsets.zero,
                decoration: BoxDecoration(
                  color: theme.colorScheme.error,
                  borderRadius: BorderRadius.circular(99),
                ),
                child: unreadCount > 9
                    ? Text(
                        unreadCount > 99 ? '99+' : '$unreadCount',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onError,
                          fontSize: 9,
                        ),
                      )
                    : const SizedBox(width: 9, height: 9),
              ),
            ),
        ],
      ),
    );
  }
}

class _ErrorNotificationPanel extends StatelessWidget {
  const _ErrorNotificationPanel({
    required this.notifications,
    required this.onClear,
    required this.onCopy,
  });

  final List<_ErrorNotification> notifications;
  final VoidCallback onClear;
  final Future<bool> Function(String) onCopy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surface,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(color: theme.colorScheme.outlineVariant),
          borderRadius: BorderRadius.circular(16),
        ),
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Error notifications',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Clear all',
                  visualDensity: VisualDensity.compact,
                  onPressed: onClear,
                  style: IconButton.styleFrom(
                    foregroundColor: theme.colorScheme.error,
                  ),
                  icon: const Icon(Icons.delete_outline_rounded, size: 19),
                ),
              ],
            ),
            const Divider(height: 1),
            const SizedBox(height: 6),
            Expanded(
              child: notifications.isEmpty
                  ? Center(
                      child: Text(
                        'No errors recorded',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  : ListView.separated(
                      primary: false,
                      itemCount: notifications.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final item = notifications[index];
                        return _ErrorNotificationRow(
                          notification: item,
                          onCopy: onCopy,
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ErrorNotificationRow extends StatefulWidget {
  const _ErrorNotificationRow({
    required this.notification,
    required this.onCopy,
  });

  final _ErrorNotification notification;
  final Future<bool> Function(String) onCopy;

  @override
  State<_ErrorNotificationRow> createState() => _ErrorNotificationRowState();
}

class _ErrorNotificationRowState extends State<_ErrorNotificationRow> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final timestamp = widget.notification.timestamp.toLocal().toString();
    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.notification.message,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 3),
                  Text(
                    timestamp.substring(0, 16),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            if (_hovering)
              _CopyErrorButton(
                message: widget.notification.message,
                onCopy: widget.onCopy,
              ),
          ],
        ),
      ),
    );
  }
}

class _CapsuleToast extends StatelessWidget {
  const _CapsuleToast({
    required this.message,
    required this.copyMessage,
    required this.isError,
    required this.onCopy,
    required this.onUndo,
  });

  final String message;
  final String copyMessage;
  final bool isError;
  final Future<bool> Function(String) onCopy;
  final VoidCallback? onUndo;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = isError
        ? theme.colorScheme.errorContainer
        : theme.colorScheme.inverseSurface;
    final foreground = isError
        ? theme.colorScheme.onErrorContainer
        : theme.colorScheme.onInverseSurface;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 460),
      child: Material(
        color: color,
        elevation: 8,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          decoration: BoxDecoration(
            border: isError
                ? Border.all(
                    color: theme.colorScheme.error.withValues(alpha: .4),
                  )
                : null,
            borderRadius: BorderRadius.circular(999),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(color: foreground),
                ),
              ),
              if (onUndo != null) ...[
                const SizedBox(width: 4),
                TextButton(
                  onPressed: onUndo,
                  style: TextButton.styleFrom(
                    foregroundColor: foreground,
                    minimumSize: const Size(0, 30),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Text('Undo'),
                ),
              ],
              if (isError) ...[
                const SizedBox(width: 5),
                _CopyErrorButton(message: copyMessage, onCopy: onCopy),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.searchController,
    required this.searchFocus,
    required this.onSearchChanged,
    required this.darkMode,
    required this.onToggleTheme,
    required this.onAddMedia,
    required this.onOpenChat,
    required this.onOpenLocked,
    required this.lockedMode,
    required this.lockedUnlocked,
    required this.onLockFolder,
    required this.errorNotifications,
    required this.unreadErrorCount,
    required this.onOpenErrorNotifications,
    required this.onClearErrors,
    required this.onCopyError,
    required this.analysisRunning,
    required this.analyzingName,
    required this.failedAnalyses,
    required this.analysisError,
    required this.onRetryAnalysis,
    required this.selectedCount,
    required this.folderSelectionCount,
    required this.canRenameSelectedFolder,
    required this.canDeleteSelectedFolders,
    required this.onClearFolderSelection,
    required this.onRenameSelectedFolder,
    required this.onDeleteSelectedFolders,
    required this.onMoveSelectedFoldersToTrash,
    required this.onSelectAll,
    required this.onClearSelection,
    required this.onFavoriteSelected,
    required this.onSendSelected,
    required this.onTrashSelected,
    required this.onMoveSelected,
    required this.onRestoreSelected,
    required this.trashMode,
    required this.onDeleteSelectedTrash,
    required this.onRestoreSelectedTrash,
    required this.onRefreshTrash,
  });

  final TextEditingController searchController;
  final FocusNode searchFocus;
  final VoidCallback onSearchChanged;
  final bool darkMode;
  final VoidCallback onToggleTheme;
  final VoidCallback onAddMedia;
  final VoidCallback onOpenChat;
  final VoidCallback onOpenLocked;
  final bool lockedMode;
  final bool lockedUnlocked;
  final VoidCallback onLockFolder;
  final List<_ErrorNotification> errorNotifications;
  final int unreadErrorCount;
  final VoidCallback onOpenErrorNotifications;
  final VoidCallback onClearErrors;
  final Future<bool> Function(String) onCopyError;
  final bool analysisRunning;
  final String? analyzingName;
  final int failedAnalyses;
  final String? analysisError;
  final VoidCallback onRetryAnalysis;
  final int selectedCount;
  final int folderSelectionCount;
  final bool canRenameSelectedFolder;
  final bool canDeleteSelectedFolders;
  final VoidCallback onClearFolderSelection;
  final VoidCallback onRenameSelectedFolder;
  final VoidCallback onDeleteSelectedFolders;
  final VoidCallback onMoveSelectedFoldersToTrash;
  final VoidCallback onSelectAll;
  final VoidCallback onClearSelection;
  final VoidCallback onFavoriteSelected;
  final VoidCallback onSendSelected;
  final VoidCallback onTrashSelected;
  final VoidCallback onMoveSelected;
  final VoidCallback onRestoreSelected;
  final bool trashMode;
  final VoidCallback onDeleteSelectedTrash;
  final VoidCallback onRestoreSelectedTrash;
  final VoidCallback onRefreshTrash;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selectedActionStyle = TextButton.styleFrom(
      minimumSize: const Size(0, 38),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      visualDensity: VisualDensity.standard,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(19)),
    );
    final headerTint = darkMode
        ? const Color(0xFF191C20).withValues(alpha: .35)
        : Colors.white.withValues(alpha: .35);
    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: Container(
          height: 64,
          color: headerTint,
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(
            children: [
              if (trashMode) ...[
                if (selectedCount > 0) ...[
                  Expanded(
                    child: SingleChildScrollView(
                      primary: false,
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '$selectedCount selected',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 8),
                          TextButton.icon(
                            onPressed: onSelectAll,
                            style: selectedActionStyle,
                            icon: const Icon(
                              Icons.select_all_rounded,
                              size: 19,
                            ),
                            label: const Text('Select all / Clear'),
                          ),
                          TextButton.icon(
                            onPressed: onDeleteSelectedTrash,
                            style: TextButton.styleFrom(
                              foregroundColor: theme.colorScheme.error,
                              minimumSize: const Size(0, 38),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              visualDensity: VisualDensity.standard,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            icon: const Icon(
                              Icons.delete_outline_rounded,
                              size: 19,
                            ),
                            label: const Text('Delete'),
                          ),
                          TextButton.icon(
                            onPressed: onRestoreSelectedTrash,
                            style: selectedActionStyle,
                            icon: const Icon(Icons.restore_rounded, size: 19),
                            label: const Text('Restore'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ] else ...[
                  Expanded(
                    child: Text(
                      'Trash',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: onSelectAll,
                    style: selectedActionStyle,
                    icon: const Icon(Icons.select_all_rounded, size: 19),
                    label: const Text('Select all / Clear'),
                  ),
                  IconButton(
                    tooltip: 'Refresh Trash',
                    onPressed: onRefreshTrash,
                    icon: _RefreshArrowIcon(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 8),
                  _buildUtilityPill(context),
                ],
              ] else if (lockedMode) ...[
                Expanded(
                  child: Text(
                    'Locked Folder • Private & excluded from AI',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (selectedCount > 0) ...[
                  Text(
                    '$selectedCount selected',
                    style: theme.textTheme.labelLarge,
                  ),
                  IconButton(
                    tooltip: 'Select all / Clear',
                    onPressed: onSelectAll,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 38,
                      height: 38,
                    ),
                    icon: const Icon(Icons.select_all_rounded),
                  ),
                  IconButton(
                    tooltip: 'Clear selection',
                    onPressed: onClearSelection,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 38,
                      height: 38,
                    ),
                    icon: const Icon(Icons.close_rounded),
                  ),
                  IconButton(
                    tooltip: 'Restore selected to Library',
                    onPressed: onRestoreSelected,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 38,
                      height: 38,
                    ),
                    icon: const Icon(Icons.drive_file_move_outline),
                  ),
                  IconButton(
                    tooltip: 'Move selected to Trash',
                    onPressed: onTrashSelected,
                    style: IconButton.styleFrom(
                      foregroundColor: theme.colorScheme.error,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(19),
                      ),
                    ),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 38,
                      height: 38,
                    ),
                    icon: const Icon(Icons.delete_outline_rounded, size: 19),
                  ),
                ],
                if (lockedUnlocked) ...[
                  const SizedBox(width: 8),
                  FilledButton.tonalIcon(
                    onPressed: onAddMedia,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 38),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(19),
                      ),
                    ),
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: const Text('Add'),
                  ),
                ],
                const SizedBox(width: 12),
                _buildUtilityPill(context),
              ] else if (folderSelectionCount > 0) ...[
                Expanded(
                  child: SingleChildScrollView(
                    primary: false,
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: 'Clear folder selection',
                          onPressed: onClearFolderSelection,
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 38,
                            height: 38,
                          ),
                          icon: const Icon(Icons.close_rounded),
                        ),
                        Text(
                          '$folderSelectionCount folder${folderSelectionCount == 1 ? '' : 's'} selected',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 8),
                        TextButton.icon(
                          onPressed: canRenameSelectedFolder
                              ? onRenameSelectedFolder
                              : null,
                          style: selectedActionStyle,
                          icon: const Icon(Icons.edit_outlined, size: 19),
                          label: const Text('Rename'),
                        ),
                        TextButton.icon(
                          onPressed: canDeleteSelectedFolders
                              ? onDeleteSelectedFolders
                              : null,
                          style: TextButton.styleFrom(
                            foregroundColor: theme.colorScheme.error,
                            minimumSize: const Size(0, 38),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(19),
                            ),
                          ),
                          icon: const Icon(
                            Icons.delete_outline_rounded,
                            size: 19,
                          ),
                          label: const Text('Delete'),
                        ),
                        TextButton.icon(
                          onPressed: onMoveSelectedFoldersToTrash,
                          style: selectedActionStyle,
                          icon: const Icon(
                            Icons.delete_outline_rounded,
                            size: 19,
                          ),
                          label: const Text('Move to Trash'),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _buildUtilityPill(
                  context,
                  includeLock: false,
                  includeTheme: false,
                ),
              ] else if (selectedCount > 0) ...[
                Expanded(
                  child: SingleChildScrollView(
                    primary: false,
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: 'Clear selection',
                          onPressed: onClearSelection,
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 38,
                            height: 38,
                          ),
                          icon: const Icon(Icons.close_rounded),
                        ),
                        Text(
                          '$selectedCount selected',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 8),
                        TextButton(
                          onPressed: onSelectAll,
                          style: selectedActionStyle,
                          child: const Text('Select all / Clear'),
                        ),
                        TextButton.icon(
                          onPressed: onFavoriteSelected,
                          style: selectedActionStyle,
                          icon: const Icon(
                            Icons.star_outline_rounded,
                            size: 18,
                          ),
                          label: const Text('Favorite'),
                        ),
                        TextButton.icon(
                          onPressed: onMoveSelected,
                          style: selectedActionStyle,
                          icon: const Icon(
                            Icons.drive_file_move_outline,
                            size: 18,
                          ),
                          label: const Text('Move'),
                        ),
                        TextButton.icon(
                          onPressed: onSendSelected,
                          style: selectedActionStyle,
                          icon: const Icon(
                            Icons.auto_awesome_outlined,
                            size: 18,
                          ),
                          label: const Text('Send to Gemini Chat'),
                        ),
                        TextButton.icon(
                          onPressed: onTrashSelected,
                          style: TextButton.styleFrom(
                            foregroundColor: theme.colorScheme.error,
                            minimumSize: const Size(0, 38),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            visualDensity: VisualDensity.standard,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(19),
                            ),
                          ),
                          icon: const Icon(
                            Icons.delete_outline_rounded,
                            size: 19,
                          ),
                          label: const Text('Move to Trash'),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _buildUtilityPill(
                  context,
                  includeLock: false,
                  includeTheme: false,
                ),
              ] else ...[
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 600),
                      child: SizedBox(
                        height: 38,
                        child: TextField(
                          controller: searchController,
                          focusNode: searchFocus,
                          onChanged: (_) => onSearchChanged(),
                          decoration: InputDecoration(
                            hintText: 'Search library...',
                            hintStyle: TextStyle(
                              fontSize: 13,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                            prefixIcon: const Icon(
                              Icons.search_rounded,
                              size: 19,
                            ),
                            prefixIconConstraints: const BoxConstraints(
                              minWidth: 40,
                              minHeight: 38,
                            ),
                            suffixIcon: searchController.text.isEmpty
                                ? null
                                : IconButton(
                                    tooltip: 'Clear search',
                                    onPressed: () {
                                      searchController.clear();
                                      onSearchChanged();
                                    },
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints.tightFor(
                                      width: 30,
                                      height: 30,
                                    ),
                                    icon: const Icon(Icons.close, size: 17),
                                  ),
                            filled: true,
                            fillColor: darkMode
                                ? const Color(0xFF23272D).withValues(alpha: .72)
                                : const Color(0xFFF1F3F4)
                                      .withValues(alpha: .82),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(19),
                              borderSide: BorderSide.none,
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(19),
                              borderSide: BorderSide.none,
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(19),
                              borderSide: BorderSide(
                                color: theme.colorScheme.primary.withValues(
                                  alpha: .45,
                                ),
                              ),
                            ),
                            contentPadding: const EdgeInsets.symmetric(
                              vertical: 8,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Tooltip(
                      message: analysisRunning
                          ? 'Analyzing ${analyzingName ?? 'your media'}'
                          : failedAnalyses > 0
                          ? '$failedAnalyses media analysis failure(s): ${analysisError ?? 'click to retry'}'
                          : 'Background analysis is ready',
                      child: InkWell(
                        onTap: failedAnalyses > 0 && !analysisRunning
                            ? onRetryAnalysis
                            : null,
                        borderRadius: BorderRadius.circular(19),
                        child: Container(
                          height: 38,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          decoration: BoxDecoration(
                            color: darkMode
                                ? const Color(0xFF23272D)
                                : const Color(0xFFF1F3F4),
                            borderRadius: BorderRadius.circular(19),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (analysisRunning)
                                const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              else
                                Icon(
                                  failedAnalyses > 0
                                      ? Icons.error_outline_rounded
                                      : Icons.cloud_done_outlined,
                                  size: 17,
                                  color: failedAnalyses > 0
                                      ? theme.colorScheme.error
                                      : theme.colorScheme.onSurfaceVariant,
                                ),
                              const SizedBox(width: 7),
                              Text(
                                analysisRunning
                                    ? 'Analyzing'
                                    : failedAnalyses > 0
                                    ? '$failedAnalyses failed'
                                    : 'Synced',
                                style: theme.textTheme.labelMedium,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonalIcon(
                      onPressed: onAddMedia,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 38),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        visualDensity: VisualDensity.standard,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(19),
                        ),
                      ),
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: const Text('Add'),
                    ),
                  ],
                ),
                const SizedBox(width: 12),
                _buildUtilityPill(context),
                const SizedBox(width: 12),
                Tooltip(
                  message: 'Open Gemini Assistant',
                  child: TextButton.icon(
                    onPressed: onOpenChat,
                    style: TextButton.styleFrom(
                      backgroundColor: darkMode
                          ? const Color(0xFF23272D)
                          : const Color(0xFFF1F3F4),
                      foregroundColor: darkMode
                          ? const Color(0xFFA8C7FA)
                          : const Color(0xFF42658A),
                      minimumSize: const Size(0, 38),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      visualDensity: VisualDensity.standard,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(19),
                      ),
                    ),
                    icon: const Icon(Icons.auto_awesome_outlined, size: 18),
                    label: const Text('Gemini'),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildUtilityPill(
    BuildContext context, {
    bool includeLock = true,
    bool includeTheme = true,
  }) {
    final theme = Theme.of(context);
    final fillColor = darkMode
        ? const Color(0xFF23272D)
        : const Color(0xFFF1F3F4);
    final children = <Widget>[];

    if (includeLock) {
      final unlocked = lockedMode && lockedUnlocked;
      children.add(
        IconButton(
          tooltip: unlocked ? 'Lock folder' : 'Locked folder',
          onPressed: unlocked ? onLockFolder : onOpenLocked,
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 38, height: 38),
          icon: CustomPaint(
            size: const Size(18, 18),
            painter: _PadlockPainter(
              color: theme.colorScheme.onSurfaceVariant,
              unlocked: unlocked,
            ),
          ),
        ),
      );
      if (includeTheme) children.add(const SizedBox(width: 4));
    }

    if (includeTheme) {
      children.add(
        IconButton(
          tooltip: darkMode ? 'Switch to light mode' : 'Switch to dark mode',
          onPressed: onToggleTheme,
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 38, height: 38),
          icon: Icon(
            darkMode ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
            size: 18,
          ),
        ),
      );
      children.add(const SizedBox(width: 4));
    }

    children.add(
      _ErrorNotificationButton(
        notifications: errorNotifications,
        unreadCount: unreadErrorCount,
        onOpen: onOpenErrorNotifications,
        onClear: onClearErrors,
        onCopy: onCopyError,
      ),
    );

    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: fillColor,
        borderRadius: BorderRadius.circular(19),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: children),
    );
  }
}

class _MediaPickerDialog extends StatefulWidget {
  const _MediaPickerDialog({
    required this.assets,
    required this.initiallySelected,
  });

  final List<MediaAsset> assets;
  final List<String> initiallySelected;

  @override
  State<_MediaPickerDialog> createState() => _MediaPickerDialogState();
}

class _MediaPickerDialogState extends State<_MediaPickerDialog> {
  late final _selected = widget.initiallySelected.toSet();

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('Attach from your Gallery (${_selected.length})'),
    content: SizedBox(
      width: 520,
      height: 440,
      child: widget.assets.isEmpty
          ? const Center(
              child: Text('No photos or videos are available in this folder.'),
            )
          : GridView.builder(
              primary: false,
              padding: const EdgeInsets.all(4),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
                childAspectRatio: .88,
              ),
              itemCount: widget.assets.length,
              itemBuilder: (context, index) {
                final asset = widget.assets[index];
                final selected = _selected.contains(asset.path);
                return Material(
                  color: selected
                      ? const Color(0xFFE7EEE5)
                      : const Color(0xFFF0F1EE),
                  borderRadius: BorderRadius.circular(13),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => setState(() {
                      if (selected) {
                        _selected.remove(asset.path);
                      } else if (_selected.length < 5) {
                        _selected.add(asset.path);
                      }
                    }),
                    child: Column(
                      children: [
                        Expanded(
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              _TileMedia(asset: asset),
                              Positioned(
                                top: 8,
                                right: 8,
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 120),
                                  width: 23,
                                  height: 23,
                                  decoration: BoxDecoration(
                                    color: selected
                                        ? _green
                                        : const Color(0x99000000),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: Colors.white70,
                                      width: 1,
                                    ),
                                  ),
                                  child: selected
                                      ? const Icon(
                                          Icons.check,
                                          color: Colors.white,
                                          size: 15,
                                        )
                                      : null,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 6,
                          ),
                          child: Text(
                            asset.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _selected.toList()),
        child: Text('Attach (${_selected.length})'),
      ),
    ],
  );
}

class _Welcome extends StatelessWidget {
  const _Welcome({required this.onChooseFolder, required this.onAddMedia});

  final VoidCallback onChooseFolder;
  final VoidCallback onAddMedia;

  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 570),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            'Your media, all in one place.',
            style: Theme.of(context).textTheme.headlineSmall
                ?.copyWith(fontWeight: FontWeight.w600, letterSpacing: -.5),
          ),
          const SizedBox(height: 11),
          Text(
            'Choose one folder on this device to build your personal photo and video library.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontSize: 15,
              height: 1.55,
            ),
          ),
          const SizedBox(height: 27),
          TextButton.icon(
            onPressed: onChooseFolder,
            icon: const Icon(Icons.folder_open_outlined),
            label: const Text('Choose media folder'),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.primary,
            ),
          ),
          const SizedBox(height: 13),
          TextButton(
            onPressed: onAddMedia,
            child: const Text('Or add selected files to a new folder'),
          ),
        ],
      ),
    ),
  );
}

class _EmptyLibrary extends StatelessWidget {
  const _EmptyLibrary({
    required this.searching,
    required this.onAddMedia,
    required this.onRefresh,
  });

  final bool searching;
  final VoidCallback onAddMedia;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(
          searching ? Icons.search_off_rounded : Icons.photo_outlined,
          size: 48,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
        const SizedBox(height: 16),
        Text(
          searching
              ? 'No media matches your search.'
              : 'No media in this folder yet.',
          style: TextStyle(
            fontSize: 17,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        if (!searching) ...[
          const SizedBox(height: 13),
          Wrap(
            spacing: 15,
            children: [
              TextButton(onPressed: onAddMedia, child: const Text('Add media')),
              TextButton(onPressed: onRefresh, child: const Text('Refresh')),
            ],
          ),
        ],
      ],
    ),
  );
}

class _RefreshArrowIcon extends StatelessWidget {
  const _RefreshArrowIcon({required this.color, this.size = 24});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: CustomPaint(painter: _RefreshArrowPainter(color)),
  );
}

class _RefreshArrowPainter extends CustomPainter {
  const _RefreshArrowPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.shortestSide * .32;
    const startAngle = -math.pi * .75;
    const sweepAngle = math.pi * 1.65;
    final strokeWidth = size.shortestSide * .1;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      startAngle,
      sweepAngle,
      false,
      paint,
    );

    final endAngle = startAngle + sweepAngle;
    final tip =
        center + Offset(math.cos(endAngle), math.sin(endAngle)) * radius;
    final direction = Offset(-math.sin(endAngle), math.cos(endAngle));
    final base = tip - direction * (size.shortestSide * .2);
    final normal = Offset(-direction.dy, direction.dx) *
        (size.shortestSide * .16);
    final arrow = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(base.dx + normal.dx, base.dy + normal.dy)
      ..lineTo(base.dx - normal.dx, base.dy - normal.dy)
      ..close();
    canvas.drawPath(
      arrow,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill,
    );
  }

  @override
  bool shouldRepaint(_RefreshArrowPainter oldDelegate) =>
      oldDelegate.color != color;
}

class _EmptyTrash extends StatelessWidget {
  const _EmptyTrash({required this.onRefresh});

  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.delete_outline_rounded,
          size: 48,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
        const SizedBox(height: 14),
        Text('Trash is empty', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 10),
        TextButton.icon(
          onPressed: onRefresh,
          icon: _RefreshArrowIcon(
            color: Theme.of(context).colorScheme.primary,
            size: 18,
          ),
          label: const Text('Refresh'),
        ),
      ],
    ),
  );
}

class _TrashGrid extends StatelessWidget {
  const _TrashGrid({
    required this.entries,
    required this.selectedPaths,
    required this.onToggleSelection,
  });

  final List<TrashEntry> entries;
  final Set<String> selectedPaths;
  final ValueChanged<TrashEntry> onToggleSelection;

  @override
  Widget build(BuildContext context) => GridView.builder(
    primary: false,
    padding: const EdgeInsets.all(22),
    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: 260,
      childAspectRatio: .95,
      crossAxisSpacing: 16,
      mainAxisSpacing: 16,
    ),
    itemCount: entries.length,
    itemBuilder: (context, index) {
      final entry = entries[index];
      final selected = selectedPaths.contains(entry.selectionKey);
      final colors = Theme.of(context).colorScheme;
      final previewAsset = entry.media.isEmpty ? null : entry.media.first.asset;
      final description = entry.isDirectory
          ? 'Folder • ${entry.media.length} supported media'
          : switch (previewAsset?.kind) {
              MediaKind.video => 'Video',
              MediaKind.generated => 'Generated',
              MediaKind.photo => 'Photo',
              null => 'Media',
            };
      return Tooltip(
        message: 'Original location: ${entry.originalPath}',
        child: Material(
          color: selected
              ? colors.primary.withValues(alpha: .13)
              : colors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(15),
            side: BorderSide(
              color: selected ? colors.primary : colors.outlineVariant,
              width: selected ? 2 : 1,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => onToggleSelection(entry),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (previewAsset != null)
                        _TileMedia(asset: previewAsset)
                      else
                        ColoredBox(
                          color: colors.surfaceContainerHighest,
                          child: Center(
                            child: Icon(
                              Icons.folder_rounded,
                              size: 52,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      if (entry.isDirectory)
                        Positioned(
                          left: 9,
                          top: 9,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: .62),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              child: Text(
                                'Folder',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ),
                      Positioned(
                        top: 8,
                        right: 8,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 120),
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            color: selected
                                ? colors.primary
                                : Colors.black.withValues(alpha: .48),
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white70),
                          ),
                          child: selected
                              ? const Icon(
                                  Icons.check_rounded,
                                  color: Colors.white,
                                  size: 16,
                                )
                              : null,
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 2),
                  child: Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 0, 10, 9),
                  child: Text(
                    description,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: colors.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _LockedGate extends StatefulWidget {
  const _LockedGate({
    required this.needsSetup,
    required this.onSubmit,
    required this.onResetPin,
  });

  final bool needsSetup;
  final Future<bool> Function(String pin, {required bool createPin}) onSubmit;
  final Future<bool> Function() onResetPin;

  @override
  State<_LockedGate> createState() => _LockedGateState();
}

class _LockedGateState extends State<_LockedGate> {
  final _pinController = TextEditingController();
  final _confirmationController = TextEditingController();
  bool _resetting = false;
  bool _submitting = false;
  String? _error;

  bool get _settingUp => widget.needsSetup || _resetting;

  @override
  void dispose() {
    _pinController.dispose();
    _confirmationController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final pin = _pinController.text;
    if (!RegExp(r'^\d{4,6}$').hasMatch(pin)) {
      setState(() => _error = 'Enter a PIN with 4 to 6 digits.');
      return;
    }
    if (_settingUp && pin != _confirmationController.text) {
      setState(() => _error = 'The PINs do not match.');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final accepted = await widget.onSubmit(pin, createPin: _settingUp);
    if (!mounted) return;
    setState(() {
      _submitting = false;
      if (!accepted) {
        _error = _settingUp ? 'Could not set this PIN.' : 'Incorrect PIN.';
      }
    });
  }

  Future<void> _resetPin() async {
    if (!await widget.onResetPin() || !mounted) return;
    setState(() {
      _resetting = true;
      _error = null;
      _pinController.clear();
      _confirmationController.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Align(
      alignment: const Alignment(0, -0.22),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const FlutterLogo(size: 42),
                const SizedBox(height: 16),
                Text(
                  _settingUp ? 'Set up Locked Folder' : 'Unlock Locked Folder',
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  _settingUp
                      ? 'Choose a 4–6 digit PIN to protect access.'
                      : 'Enter your PIN to view private media.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: TextField(
                    controller: _pinController,
                    autofocus: true,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    maxLength: 6,
                    textAlign: TextAlign.center,
                    style: const TextStyle(letterSpacing: 6),
                    decoration: InputDecoration(
                      labelText: _settingUp ? 'New PIN' : 'PIN',
                      counterText: '',
                      hintText: '••••',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: BorderSide(
                          color: theme.colorScheme.primary,
                        ),
                      ),
                    ),
                    onSubmitted: (_) {
                      if (!_settingUp) _submit();
                    },
                  ),
                ),
                if (_settingUp) ...[
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    child: TextField(
                      controller: _confirmationController,
                      obscureText: true,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      maxLength: 6,
                      textAlign: TextAlign.center,
                      style: const TextStyle(letterSpacing: 6),
                      decoration: InputDecoration(
                        labelText: 'Confirm PIN',
                        counterText: '',
                        hintText: '••••',
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: theme.colorScheme.primary,
                          ),
                        ),
                      ),
                      onSubmitted: (_) => _submit(),
                    ),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 9),
                  Text(
                    _error!,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ],
                const SizedBox(height: 18),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: _submitting ? null : _submit,
                    child: _submitting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(_settingUp ? 'Create PIN' : 'Unlock'),
                  ),
                ),
                if (!_settingUp)
                  TextButton(
                    onPressed: _resetPin,
                    child: const Text('Reset PIN'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LockedEmpty extends StatelessWidget {
  const _LockedEmpty({required this.onLock});

  final VoidCallback onLock;

  @override
  Widget build(BuildContext context) => Align(
    alignment: const Alignment(0, -0.22),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        CustomPaint(
          size: const Size(36, 36),
          painter: _PadlockPainter(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            unlocked: true,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          'Locked Folder is empty',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 4),
        Text(
          'Move private photos or videos here from the gallery.',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      ],
    ),
  );
}

class _FolderCollections extends StatelessWidget {
  const _FolderCollections({
    required this.folders,
    required this.selectedFolders,
    required this.onSelectFolder,
    required this.onOpenFolder,
    required this.onContextMenu,
  });

  final Map<String, List<MediaAsset>> folders;
  final Set<String> selectedFolders;
  final ValueChanged<String> onSelectFolder;
  final ValueChanged<String> onOpenFolder;
  final void Function(String folder, Offset position) onContextMenu;

  @override
  Widget build(BuildContext context) {
    if (folders.isEmpty) {
      return const Center(child: Text('No folders contain media.'));
    }
    return GridView.builder(
      primary: false,
      padding: const EdgeInsets.all(24),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 250,
        childAspectRatio: 1.25,
        crossAxisSpacing: 18,
        mainAxisSpacing: 18,
      ),
      itemCount: folders.length,
      itemBuilder: (context, index) {
        final entry = folders.entries.elementAt(index);
        final selected = selectedFolders.contains(entry.key);
        final colors = Theme.of(context).colorScheme;
        return Listener(
          onPointerDown: (event) {
            if (event.buttons & kPrimaryMouseButton != 0) {
              onSelectFolder(entry.key);
            }
          },
          child: Material(
            color: selected
                ? colors.primary.withValues(alpha: .14)
                : colors.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(
                color: selected ? colors.primary : Colors.transparent,
                width: selected ? 2 : 0,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () {},
              onDoubleTap: () => onOpenFolder(entry.key),
              onSecondaryTapUp: (details) =>
                  onContextMenu(entry.key, details.globalPosition),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        entry.value.isEmpty
                            ? ColoredBox(
                                color: colors.surfaceContainerHighest,
                                child: Center(
                                  child: Icon(
                                    Icons.photo_outlined,
                                    size: 48,
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              )
                            : _TileMedia(asset: entry.value.first),
                        if (selected)
                          Positioned(
                            top: 8,
                            right: 8,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: colors.primary,
                                shape: BoxShape.circle,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(3),
                                child: Icon(
                                  Icons.check_rounded,
                                  size: 18,
                                  color: colors.onPrimary,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(13, 10, 13, 11),
                    child: Row(
                      children: [
                        const Icon(Icons.folder_outlined, size: 19),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Text(
                            entry.key,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w500),
                          ),
                        ),
                        Text(
                          '${entry.value.length}',
                          style: TextStyle(color: colors.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _MediaGrid extends StatefulWidget {
  const _MediaGrid({
    required this.assets,
    required this.favorites,
    required this.selectedPaths,
    required this.onOpen,
    required this.onToggleFavorite,
    required this.onToggleSelection,
    required this.onContextMenu,
    this.lockedMode = false,
  });

  final List<MediaAsset> assets;
  final Set<String> favorites;
  final Set<String> selectedPaths;
  final ValueChanged<MediaAsset> onOpen;
  final ValueChanged<MediaAsset> onToggleFavorite;
  final ValueChanged<MediaAsset> onToggleSelection;
  final void Function(MediaAsset asset, Offset position) onContextMenu;
  final bool lockedMode;

  @override
  State<_MediaGrid> createState() => _MediaGridState();
}

class _MediaGridState extends State<_MediaGrid> {
  final _scrollController = ScrollController();
  final _aspectRatios = <String, double>{};
  final _dateOffsets = <({double offset, String label})>[];
  Timer? _dateIndicatorTimer;
  String? _activeDate;
  bool _showDateIndicator = false;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_handleScroll);
  }

  void _handleScroll() {
    if (!_scrollController.hasClients || _dateOffsets.isEmpty) return;
    final offset = _scrollController.offset + 48;
    var label = _dateOffsets.first.label;
    for (final section in _dateOffsets) {
      if (section.offset > offset) break;
      label = section.label;
    }
    _dateIndicatorTimer?.cancel();
    if (!_showDateIndicator || _activeDate != label) {
      setState(() {
        _showDateIndicator = true;
        _activeDate = label;
      });
    }
    _dateIndicatorTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _showDateIndicator = false);
    });
  }

  void _updateAspectRatio(MediaAsset asset, double ratio) {
    if (!mounted || !ratio.isFinite || ratio <= 0) return;
    if ((_aspectRatios[asset.path] ?? 0) == ratio) return;
    setState(() => _aspectRatios[asset.path] = ratio);
  }

  @override
  void dispose() {
    _dateIndicatorTimer?.cancel();
    _scrollController.removeListener(_handleScroll);
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth - 20;
      final groups = <DateTime, List<MediaAsset>>{};
      for (final asset in widget.assets) {
        final day = DateUtils.dateOnly(asset.modifiedAt);
        groups.putIfAbsent(day, () => []).add(asset);
      }
      final slivers = <Widget>[];
      _dateOffsets.clear();
      var estimatedOffset = 0.0;
      for (final entry in groups.entries) {
        _dateOffsets.add((
          offset: estimatedOffset,
          label: _galleryIndicatorLabel(entry.key),
        ));
        final rows = _justifiedRows(
          entry.value,
          width,
          _justifiedRowHeight,
          _aspectRatios,
        );
        for (var rowIndex = 0; rowIndex < rows.length; rowIndex++) {
          final row = rows[rowIndex];
          final aspectSum = row.fold<double>(
            0,
            (total, asset) =>
                total + (_aspectRatios[asset.path] ?? _fallbackAspect(asset)),
          );
          final gaps = 5 * (row.length - 1);
          final shortLastRow =
              rowIndex == rows.length - 1 &&
              aspectSum < width / _justifiedRowHeight;
          estimatedOffset +=
              (shortLastRow
                  ? _justifiedRowHeight
                  : (width - gaps) / aspectSum) +
              5;
        }
        slivers.add(
          SliverList(
            delegate: SliverChildBuilderDelegate((context, rowIndex) {
              final row = rows[rowIndex];
              final aspectSum = row.fold<double>(
                0,
                (total, asset) =>
                    total +
                    (_aspectRatios[asset.path] ?? _fallbackAspect(asset)),
              );
              final shortLastRow =
                  rowIndex == rows.length - 1 &&
                  aspectSum < width / _justifiedRowHeight;
              return _buildRow(row, width, shortLastRow: shortLastRow);
            }, childCount: rows.length),
          ),
        );
      }
      return Stack(
        children: [
          Scrollbar(
            controller: _scrollController,
            thumbVisibility: true,
            child: CustomScrollView(
              controller: _scrollController,
              primary: false,
              slivers: [
                for (final sliver in slivers)
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    sliver: sliver,
                  ),
                const SliverToBoxAdapter(child: SizedBox(height: 20)),
              ],
            ),
          ),
          Positioned(
            top: 12,
            right: 18,
            child: IgnorePointer(
              child: AnimatedOpacity(
                opacity: _showDateIndicator ? 1 : 0,
                duration: const Duration(milliseconds: 150),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surface
                        .withValues(alpha: .88),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: Theme.of(context).colorScheme.outlineVariant
                          .withValues(alpha: .7),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.calendar_today_outlined, size: 14),
                      const SizedBox(width: 7),
                      Text(
                        _activeDate ?? '',
                        style: Theme.of(context).textTheme.labelMedium,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    },
  );

  Widget _buildRow(
    List<MediaAsset> row,
    double width, {
    required bool shortLastRow,
  }) {
    final aspects = row
        .map((asset) => _aspectRatios[asset.path] ?? _fallbackAspect(asset))
        .toList(growable: false);
    final gaps = 5 * (row.length - 1);
    final aspectSum = aspects.fold<double>(
      0,
      (total, aspect) => total + aspect,
    );
    final rowHeight = shortLastRow
        ? _justifiedRowHeight
        : (width - gaps) / aspectSum;
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: SizedBox(
        height: rowHeight,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var index = 0; index < row.length; index++) ...[
              if (index > 0) const SizedBox(width: 5),
              if (shortLastRow)
                SizedBox(
                  width: aspects[index] * rowHeight,
                  child: _buildTile(row[index]),
                )
              else
                Expanded(
                  flex: (aspects[index] * 100).round(),
                  child: _buildTile(row[index]),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTile(MediaAsset asset) => _MediaTile(
    asset: asset,
    favorite:
        !widget.lockedMode &&
        widget.favorites.contains(p.normalize(p.absolute(asset.path))),
    allowFavorite: !widget.lockedMode,
    selected: widget.selectedPaths.contains(asset.path),
    onOpen: () => widget.onOpen(asset),
    onFavorite: () => widget.onToggleFavorite(asset),
    onSelect: () => widget.onToggleSelection(asset),
    onContextMenu: (position) => widget.onContextMenu(asset, position),
    onAspectRatio: (ratio) => _updateAspectRatio(asset, ratio),
  );
}

List<List<MediaAsset>> _justifiedRows(
  List<MediaAsset> assets,
  double width,
  double targetHeight,
  Map<String, double> aspectRatios,
) {
  final rows = <List<MediaAsset>>[];
  var current = <MediaAsset>[];
  var aspectSum = 0.0;
  for (final asset in assets) {
    current.add(asset);
    aspectSum += aspectRatios[asset.path] ?? _fallbackAspect(asset);
    if (aspectSum >= width / targetHeight) {
      rows.add(current);
      current = [];
      aspectSum = 0;
    }
  }
  if (current.isNotEmpty) rows.add(current);
  return rows;
}

double _fallbackAspect(MediaAsset asset) =>
    asset.kind == MediaKind.video ? 16 / 9 : 4 / 3;

String _galleryIndicatorLabel(DateTime day) {
  final today = DateUtils.dateOnly(DateTime.now());
  if (day == today) return 'Today';
  if (day == today.subtract(const Duration(days: 1))) return 'Yesterday';
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return day.year == today.year
      ? '${months[day.month - 1]} ${day.day}'
      : '${months[day.month - 1]} ${day.year}';
}

class _MediaTile extends StatefulWidget {
  const _MediaTile({
    required this.asset,
    required this.favorite,
    required this.allowFavorite,
    required this.selected,
    required this.onOpen,
    required this.onFavorite,
    required this.onSelect,
    required this.onContextMenu,
    required this.onAspectRatio,
  });

  final MediaAsset asset;
  final bool favorite;
  final bool allowFavorite;
  final bool selected;
  final VoidCallback onOpen;
  final VoidCallback onFavorite;
  final VoidCallback onSelect;
  final ValueChanged<Offset> onContextMenu;
  final ValueChanged<double> onAspectRatio;

  @override
  State<_MediaTile> createState() => _MediaTileState();
}

class _MediaTileState extends State<_MediaTile> {
  var _hovered = false;
  ImageStream? _aspectStream;
  ImageStreamListener? _aspectListener;

  @override
  void initState() {
    super.initState();
    _loadAspectRatio();
  }

  @override
  void didUpdateWidget(covariant _MediaTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.path != widget.asset.path) _loadAspectRatio();
  }

  void _loadAspectRatio() {
    final oldStream = _aspectStream;
    final oldListener = _aspectListener;
    if (oldStream != null && oldListener != null) {
      oldStream.removeListener(oldListener);
    }
    if (widget.asset.kind == MediaKind.video) return;
    final stream = FileImage(File(widget.asset.path))
        .resolve(const ImageConfiguration());
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (imageInfo, _) {
        final ratio = imageInfo.image.width / imageInfo.image.height;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onAspectRatio(ratio);
        });
        stream.removeListener(listener);
        if (identical(_aspectStream, stream)) {
          _aspectStream = null;
          _aspectListener = null;
        }
        imageInfo.dispose();
      },
      onError: (Object error, StackTrace? stackTrace) {
        stream.removeListener(listener);
        if (identical(_aspectStream, stream)) {
          _aspectStream = null;
          _aspectListener = null;
        }
      },
    );
    _aspectStream = stream;
    _aspectListener = listener;
    stream.addListener(listener);
  }

  @override
  void dispose() {
    final stream = _aspectStream;
    final listener = _aspectListener;
    if (stream != null && listener != null) stream.removeListener(listener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => _hovered = true),
    onExit: (_) => setState(() => _hovered = false),
    child: GestureDetector(
      onTap: widget.onOpen,
      onSecondaryTapUp: (details) =>
          widget.onContextMenu(details.globalPosition),
      child: AnimatedScale(
        scale: _hovered ? 1.02 : 1,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Stack(
            fit: StackFit.expand,
            children: [
              _TileMedia(asset: widget.asset),
              if (widget.selected) const ColoredBox(color: Color(0x223D6EAA)),
              Positioned(
                top: 5,
                left: 5,
                child: AnimatedOpacity(
                  opacity: _hovered || widget.selected ? 1 : 0,
                  duration: const Duration(milliseconds: 130),
                  child: IconButton(
                    onPressed: widget.onSelect,
                    tooltip: widget.selected ? 'Deselect item' : 'Select item',
                    style: IconButton.styleFrom(
                      minimumSize: const Size(32, 32),
                      fixedSize: const Size(32, 32),
                      padding: EdgeInsets.zero,
                      backgroundColor: widget.selected
                          ? const Color(0xFFA8C7FA)
                          : const Color(0x99000000),
                      foregroundColor: widget.selected
                          ? const Color(0xFF17202A)
                          : Colors.white,
                    ),
                    icon: Icon(
                      widget.selected
                          ? Icons.check_rounded
                          : Icons.radio_button_unchecked_rounded,
                      size: widget.selected ? 20 : 16,
                    ),
                  ),
                ),
              ),
              if (widget.allowFavorite)
                Positioned(
                  top: 5,
                  right: 5,
                  child: AnimatedOpacity(
                    opacity: _hovered || widget.favorite ? 1 : 0,
                    duration: const Duration(milliseconds: 130),
                    child: IconButton(
                      onPressed: widget.onFavorite,
                      tooltip: widget.favorite
                          ? 'Remove favorite'
                          : 'Add favorite',
                      style: IconButton.styleFrom(
                        minimumSize: const Size(32, 32),
                        fixedSize: const Size(32, 32),
                        padding: EdgeInsets.zero,
                        backgroundColor: const Color(0x99000000),
                        foregroundColor: widget.favorite
                            ? const Color(0xFFFFD1C9)
                            : Colors.white,
                      ),
                      icon: Icon(
                        widget.favorite
                            ? Icons.star_rounded
                            : Icons.star_border_rounded,
                        size: 19,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _TileMedia extends StatefulWidget {
  const _TileMedia({required this.asset});

  final MediaAsset asset;

  @override
  State<_TileMedia> createState() => _TileMediaState();
}

class _TileMediaState extends State<_TileMedia> {
  late final _library = LocalLibrary();
  late Future<String?> _thumbnail;
  late Future<Duration?> _duration;

  @override
  void initState() {
    super.initState();
    _loadThumbnail();
  }

  @override
  void didUpdateWidget(covariant _TileMedia oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.path != widget.asset.path) _loadThumbnail();
  }

  void _loadThumbnail() {
    _thumbnail = _library.videoThumbnail(widget.asset);
    _duration = _library.videoDuration(widget.asset);
  }

  @override
  Widget build(BuildContext context) {
    final asset = widget.asset;
    if (asset.kind == MediaKind.video) {
      return FutureBuilder<String?>(
        future: _thumbnail,
        builder: (context, snapshot) {
          return FutureBuilder<Duration?>(
            future: _duration,
            builder: (context, durationSnapshot) {
              final duration = durationSnapshot.data;
              final durationText = duration == null
                  ? '--:--'
                  : _formatThumbnailDuration(duration);
              final durationTooltip = durationSnapshot.hasError
                  ? 'Could not read video duration'
                  : duration == null
                  ? 'Video duration unavailable'
                  : durationText;
              return Container(
                color: const Color(0xFF282C29),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (snapshot.data != null)
                      Image.file(
                        File(snapshot.data!),
                        fit: BoxFit.cover,
                        cacheWidth: 640,
                        errorBuilder: (_, _, _) => const SizedBox(),
                      ),
                    if (snapshot.connectionState != ConnectionState.done &&
                        snapshot.data == null)
                      const _ShimmerTile(),
                    if (snapshot.connectionState == ConnectionState.done &&
                        snapshot.data == null)
                      const Center(
                        child: Icon(
                          Icons.movie_outlined,
                          size: 38,
                          color: Color(0xFF9AA0A6),
                        ),
                      ),
                    Positioned(
                      right: 7,
                      bottom: 7,
                      child: Tooltip(
                        message: durationTooltip,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xAA111315),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 13,
                              ),
                              const SizedBox(width: 2),
                              Text(
                                durationText,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      );
    }
    return Image.file(
      File(asset.path),
      fit: BoxFit.cover,
      cacheWidth: 840,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) =>
          wasSynchronouslyLoaded || frame != null
          ? child
          : const _ShimmerTile(),
      errorBuilder: (_, _, _) => Container(
        color: const Color(0xFF23272D),
        child: const Center(
          child: Icon(
            Icons.broken_image_outlined,
            color: Color(0xFF9AA0A6),
            size: 35,
          ),
        ),
      ),
    );
  }
}

class _ShimmerTile extends StatefulWidget {
  const _ShimmerTile();

  @override
  State<_ShimmerTile> createState() => _ShimmerTileState();
}

class _ShimmerTileState extends State<_ShimmerTile>
    with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1250),
  )..repeat();

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _animation,
    builder: (context, _) {
      final dark = Theme.of(context).brightness == Brightness.dark;
      final shift = -1.6 + _animation.value * 3.2;
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment(shift, 0),
            end: Alignment(shift + 1, 0),
            colors: dark
                ? const [
                    Color(0xFF1E2227),
                    Color(0xFF2A3037),
                    Color(0xFF1E2227),
                  ]
                : const [
                    Color(0xFFE8EAED),
                    Color(0xFFF4F5F6),
                    Color(0xFFE8EAED),
                  ],
          ),
        ),
      );
    },
  );
}

class _MediaViewer extends StatefulWidget {
  const _MediaViewer({
    required this.asset,
    required this.analysis,
    required this.analysisListenable,
    required this.favorite,
    required this.lockedMode,
    required this.previousAsset,
    required this.nextAsset,
    required this.onNavigate,
    required this.onFavorite,
    required this.onRename,
    required this.onTrash,
    required this.onMoveToLocked,
    required this.onRestore,
    required this.onAskAi,
    required this.onError,
  });

  final MediaAsset asset;
  final MediaAnalysis? analysis;
  final ValueListenable<Map<String, MediaAnalysis>> analysisListenable;
  final bool favorite;
  final bool lockedMode;
  final MediaAsset? previousAsset;
  final MediaAsset? nextAsset;
  final ValueChanged<MediaAsset> onNavigate;
  final Future<void> Function() onFavorite;
  final VoidCallback onRename;
  final VoidCallback onTrash;
  final VoidCallback onMoveToLocked;
  final VoidCallback onRestore;
  final VoidCallback onAskAi;
  final ValueChanged<String> onError;

  @override
  State<_MediaViewer> createState() => _MediaViewerState();
}

enum _ViewerAction { favorite, rename, trash, moveToLocked, restore }

class _MediaViewerState extends State<_MediaViewer> {
  final FocusNode _viewerFocusNode = FocusNode(debugLabel: 'media-viewer');
  Player? _player;
  VideoController? _videoController;
  StreamSubscription<bool>? _playingSubscription;
  StreamSubscription<dynamic>? _videoParamsSubscription;
  Timer? _pendingSeek;
  Timer? _seekFeedbackTimer;
  Timer? _headerHideTimer;
  DateTime? _lastPointerDown;
  int _tapCount = 0;
  int? _zoomPointer;
  Offset? _zoomStart;
  Offset? _zoomFocalPoint;
  ImageStream? _imageStream;
  ImageStreamListener? _imageStreamListener;
  String? _seekFeedback;
  double _zoomStartScale = 1;
  double _zoomScale = 1;
  double? _imageAspectRatio;
  Size _stageSize = Size.zero;
  bool _isPlaying = false;
  late bool _favorite;
  bool _hovered = false;
  bool _hoveringHeader = false;
  bool _showInfo = false;
  Size? _imageDimensions;

  bool get _isVideo => widget.asset.kind == MediaKind.video;

  bool get _showHeader => _hovered || _hoveringHeader;

  String get _detailResolution {
    final size = _isVideo
        ? Size(
            (_player?.state.width ?? 0).toDouble(),
            (_player?.state.height ?? 0).toDouble(),
          )
        : _imageDimensions;
    if (size == null || size.width == 0 || size.height == 0) {
      return 'Not available';
    }
    return '${size.width.round()} × ${size.height.round()}';
  }

  double? get _mediaAspectRatio {
    if (_isVideo) {
      final width = _player?.state.width;
      final height = _player?.state.height;
      if (width != null && height != null && height > 0) {
        return width / height;
      }
    }
    return _imageAspectRatio;
  }

  @override
  void initState() {
    super.initState();
    _favorite = widget.favorite;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _viewerFocusNode.requestFocus();
    });
    if (_isVideo) {
      _player = Player(
        configuration: const PlayerConfiguration(
          logLevel: MPVLogLevel.error,
          bufferSize: 64 * 1024 * 1024,
        ),
      );
      _videoController = VideoController(_player!);
      final player = _player!;
      _isPlaying = player.state.playing;
      _videoParamsSubscription = player.stream.videoParams.listen((_) {
        if (mounted) setState(() {});
      });
      _playingSubscription = player.stream.playing.listen((playing) {
        if (mounted) {
          setState(() => _isPlaying = playing);
        }
      });
      _openVideo(player);
    } else {
      _loadImageAspectRatio();
    }
  }

  void _loadImageAspectRatio() {
    final stream = FileImage(File(widget.asset.path))
        .resolve(const ImageConfiguration());
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (imageInfo, _) {
        if (mounted) {
          setState(() {
            _imageAspectRatio = imageInfo.image.width / imageInfo.image.height;
            _imageDimensions = Size(
              imageInfo.image.width.toDouble(),
              imageInfo.image.height.toDouble(),
            );
          });
        }
        stream.removeListener(listener);
        _imageStream = null;
        _imageStreamListener = null;
        imageInfo.dispose();
      },
      onError: (Object error, StackTrace? stackTrace) {
        stream.removeListener(listener);
        _imageStream = null;
        _imageStreamListener = null;
      },
    );
    _imageStream = stream;
    _imageStreamListener = listener;
    stream.addListener(listener);
  }

  @override
  void dispose() {
    _pendingSeek?.cancel();
    _seekFeedbackTimer?.cancel();
    _headerHideTimer?.cancel();
    _videoParamsSubscription?.cancel();
    _playingSubscription?.cancel();
    final imageStream = _imageStream;
    final imageStreamListener = _imageStreamListener;
    if (imageStream != null && imageStreamListener != null) {
      imageStream.removeListener(imageStreamListener);
    }
    _player?.dispose();
    _viewerFocusNode.dispose();
    super.dispose();
  }

  Future<void> _openVideo(Player player) async {
    try {
      await player.open(Media(widget.asset.path), play: true);
      if (mounted) {
        setState(() => _isPlaying = player.state.playing);
      }
    } catch (error) {
      _showPlaybackError('Could not open video: $error');
    }
  }

  Future<void> _togglePlayback() async {
    final player = _player;
    if (player == null) return;
    try {
      await player.playOrPause();
    } catch (error) {
      _showPlaybackError('Could not toggle video playback: $error');
    }
  }

  Future<void> _seekBy(Duration offset, {required String label}) async {
    final player = _player;
    if (player == null) return;
    final target = player.state.position + offset;
    final duration = player.state.duration;
    final clamped = target < Duration.zero
        ? Duration.zero
        : duration > Duration.zero && target > duration
        ? duration
        : target;
    try {
      await player.seek(clamped);
      if (!mounted) return;
      _seekFeedbackTimer?.cancel();
      setState(() => _seekFeedback = label);
      _seekFeedbackTimer = Timer(const Duration(milliseconds: 850), () {
        if (mounted) setState(() => _seekFeedback = null);
      });
    } catch (error) {
      _showPlaybackError('Could not seek in video: $error');
    }
  }

  void _handlePointerDown(PointerDownEvent event) {
    final mediaRect = _fittedMediaRect(_stageSize);
    final videoControlsRect = Rect.fromLTWH(
      mediaRect.left,
      mediaRect.bottom - 58,
      mediaRect.width,
      58,
    );
    if (event.kind != PointerDeviceKind.mouse ||
        event.buttons != kPrimaryMouseButton ||
        !mediaRect.contains(event.localPosition) ||
        (_isVideo && videoControlsRect.contains(event.localPosition))) {
      return;
    }
    final now = DateTime.now();
    if (_lastPointerDown != null &&
        now.difference(_lastPointerDown!) <= kDoubleTapTimeout &&
        _tapCount < 3) {
      _tapCount++;
    } else {
      _tapCount = 1;
      _pendingSeek?.cancel();
    }
    _lastPointerDown = now;
    if (_tapCount == 3) {
      _pendingSeek?.cancel();
      _zoomPointer = event.pointer;
      _zoomStart = event.localPosition;
      _zoomFocalPoint = event.localPosition;
      _zoomStartScale = _zoomScale;
      return;
    }
    if (_tapCount == 2 && _isVideo) {
      _pendingSeek?.cancel();
    }
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (_zoomPointer != event.pointer ||
        _zoomStart == null ||
        _zoomFocalPoint == null) {
      return;
    }
    final dragDistance = (event.localPosition - _zoomStart!).distance;
    setState(() {
      _zoomScale = (_zoomStartScale + dragDistance / 90).clamp(1.0, 6.0);
    });
  }

  void _handlePointerUp(PointerEvent event) {
    if (_zoomPointer == event.pointer) {
      setState(() {
        _zoomPointer = null;
        _zoomStart = null;
        _zoomFocalPoint = null;
        _zoomStartScale = 1;
        _zoomScale = 1;
        _tapCount = 0;
      });
      return;
    }
    if (_tapCount == 2 && _isVideo) {
      _pendingSeek?.cancel();
      final localPosition = event.localPosition;
      final direction = localPosition.dx >= _stageSize.width / 2 ? 1 : -1;
      final label = direction > 0 ? '+5 sec' : '-5 sec';
      _pendingSeek = Timer(kDoubleTapTimeout, () {
        if (mounted && _tapCount == 2) {
          _seekBy(Duration(seconds: direction * 5), label: label);
        }
      });
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.space:
        if (_isVideo) {
          _togglePlayback();
          return KeyEventResult.handled;
        }
        break;
      case LogicalKeyboardKey.arrowRight:
        if (_isVideo) {
          _seekBy(const Duration(seconds: 5), label: '+5 sec');
          return KeyEventResult.handled;
        }
        if (widget.nextAsset != null) {
          widget.onNavigate(widget.nextAsset!);
          return KeyEventResult.handled;
        }
        break;
      case LogicalKeyboardKey.arrowLeft:
        if (_isVideo) {
          _seekBy(const Duration(seconds: -5), label: '-5 sec');
          return KeyEventResult.handled;
        }
        if (widget.previousAsset != null) {
          widget.onNavigate(widget.previousAsset!);
          return KeyEventResult.handled;
        }
        break;
      case LogicalKeyboardKey.keyI:
        setState(() => _showInfo = !_showInfo);
        return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Size _fittedMediaSize(Size stageSize) {
    final aspectRatio = _mediaAspectRatio;
    if (aspectRatio == null || aspectRatio <= 0) return stageSize;
    final width = math.min(stageSize.width, stageSize.height * aspectRatio);
    return Size(width, width / aspectRatio);
  }

  Rect _fittedMediaRect(Size stageSize) {
    final mediaSize = _fittedMediaSize(stageSize);
    return Rect.fromLTWH(
      (stageSize.width - mediaSize.width) / 2,
      (stageSize.height - mediaSize.height) / 2,
      mediaSize.width,
      mediaSize.height,
    );
  }

  void _handleMouseHover(PointerHoverEvent event) {
    final overHeaderControl =
        event.localPosition.dy <= 58 ||
        event.localPosition.dx <= 58 ||
        event.localPosition.dx >= _stageSize.width - 58;
    final hoveringMedia = _fittedMediaRect(_stageSize)
        .contains(event.localPosition);
    if (_hovered != hoveringMedia || _hoveringHeader != overHeaderControl) {
      setState(() {
        _hovered = hoveringMedia;
        _hoveringHeader = overHeaderControl;
      });
    }
    _headerHideTimer?.cancel();
    _headerHideTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted && (_hovered || _hoveringHeader)) {
        setState(() {
          _hovered = false;
          _hoveringHeader = false;
        });
      }
    });
  }

  void _handleMouseExit(PointerExitEvent event) {
    _headerHideTimer?.cancel();
    if (_hovered || _hoveringHeader) {
      setState(() {
        _hovered = false;
        _hoveringHeader = false;
      });
    }
  }

  void _handlePointerCancel() {
    _pendingSeek?.cancel();
    setState(() {
      _zoomPointer = null;
      _zoomStart = null;
      _zoomFocalPoint = null;
      _zoomStartScale = 1;
      _zoomScale = 1;
      _tapCount = 0;
    });
  }

  void _showPlaybackError(String message) {
    if (!mounted) return;
    widget.onError(message);
  }

  Future<void> _handleAction(_ViewerAction action) async {
    switch (action) {
      case _ViewerAction.favorite:
        try {
          await widget.onFavorite();
          if (mounted) setState(() => _favorite = !_favorite);
        } catch (error) {
          widget.onError('Could not update favorite: $error');
        }
        break;
      case _ViewerAction.rename:
        widget.onRename();
        break;
      case _ViewerAction.trash:
        widget.onTrash();
        break;
      case _ViewerAction.moveToLocked:
        widget.onMoveToLocked();
        break;
      case _ViewerAction.restore:
        widget.onRestore();
        break;
    }
  }

  @override
  Widget build(BuildContext context) => Shortcuts(
    shortcuts: const {
      SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
    },
    child: Actions(
      actions: {
        DismissIntent: CallbackAction<DismissIntent>(
          onInvoke: (_) {
            final navigator = Navigator.of(context);
            if (navigator.canPop()) navigator.pop();
            return null;
          },
        ),
      },
      child: Focus(
        focusNode: _viewerFocusNode,
        onKeyEvent: _handleKeyEvent,
        child: Dialog.fullscreen(
          backgroundColor: const Color(0xFF0B0D0F),
          child: MouseRegion(
            onHover: _handleMouseHover,
            onExit: _handleMouseExit,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: _handlePointerDown,
              onPointerMove: _handlePointerMove,
              onPointerUp: _handlePointerUp,
              onPointerCancel: (_) => _handlePointerCancel(),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  _stageSize = Size(
                    constraints.maxWidth,
                    constraints.maxHeight,
                  );
                  final mediaSize = _fittedMediaSize(_stageSize);
                  final focal = _zoomFocalPoint ?? Offset.zero;
                  final transform = Matrix4.identity()
                    ..translateByDouble(
                      focal.dx * (1 - _zoomScale),
                      focal.dy * (1 - _zoomScale),
                      0,
                      1,
                    )
                    ..scaleByDouble(_zoomScale, _zoomScale, 1, 1);
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      ClipRect(
                        child: Transform(
                          alignment: Alignment.topLeft,
                          transform: transform,
                          child: Center(
                            child: SizedBox.fromSize(
                              size: mediaSize,
                              child: _isVideo
                                  ? Video(
                                      controller: _videoController!,
                                      fit: BoxFit.contain,
                                      filterQuality: FilterQuality.high,
                                      controls: NoVideoControls,
                                    )
                                  : Image.file(
                                      File(widget.asset.path),
                                      fit: BoxFit.contain,
                                      filterQuality: FilterQuality.high,
                                      errorBuilder: (_, _, _) => const Center(
                                        child: Icon(
                                          Icons.broken_image_outlined,
                                          color: Colors.white54,
                                          size: 45,
                                        ),
                                      ),
                                    ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: 10,
                        left: 10,
                        right: 12,
                        child: IgnorePointer(
                          ignoring: !_showHeader,
                          child: AnimatedOpacity(
                            opacity: _showHeader ? 1 : 0,
                            duration: const Duration(milliseconds: 180),
                            child: Row(
                              children: [
                                IconButton(
                                  onPressed: () => Navigator.pop(context),
                                  tooltip: 'Close preview (Esc)',
                                  color: Colors.white,
                                  icon: const Icon(Icons.close_rounded),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        widget.asset.name,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 15,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        '${_formatBytes(widget.asset.size)}  ·  ${_formatDate(widget.asset.modifiedAt)}',
                                        style: const TextStyle(
                                          color: Colors.white60,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  tooltip: _showInfo
                                      ? 'Close info (i)'
                                      : 'Show info (i)',
                                  onPressed: () =>
                                      setState(() => _showInfo = !_showInfo),
                                  color: Colors.white,
                                  icon: Icon(
                                    _showInfo
                                        ? Icons.info_rounded
                                        : Icons.info_outline_rounded,
                                  ),
                                ),
                                PopupMenuButton<_ViewerAction>(
                                  tooltip: 'Media actions',
                                  padding: EdgeInsets.zero,
                                  elevation: 10,
                                  color: const Color(0xFF292B29),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                    side: const BorderSide(
                                      color: Color(0x66FFFFFF),
                                    ),
                                  ),
                                  onSelected: (action) =>
                                      unawaited(_handleAction(action)),
                                  child: Container(
                                    width: 42,
                                    height: 42,
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      color: const Color(0x66000000),
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: const CustomPaint(
                                      size: Size(24, 24),
                                      painter: _MoreActionsIconPainter(),
                                    ),
                                  ),
                                  itemBuilder: (context) => [
                                    if (!widget.lockedMode)
                                      PopupMenuItem(
                                        value: _ViewerAction.favorite,
                                        child: Row(
                                          children: [
                                            Icon(
                                              _favorite
                                                  ? Icons.favorite_rounded
                                                  : Icons
                                                        .favorite_border_rounded,
                                              color: _favorite
                                                  ? const Color(0xFFFFBBAE)
                                                  : Colors.white,
                                              size: 19,
                                            ),
                                            const SizedBox(width: 12),
                                            Text(
                                              _favorite
                                                  ? 'Remove favorite'
                                                  : 'Add favorite',
                                              style: const TextStyle(
                                                color: Colors.white,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    if (!widget.lockedMode)
                                      const PopupMenuItem(
                                        value: _ViewerAction.rename,
                                        child: Row(
                                          children: [
                                            Icon(
                                              Icons.edit_outlined,
                                              color: Colors.white,
                                              size: 19,
                                            ),
                                            SizedBox(width: 12),
                                            Text(
                                              'Rename',
                                              style: TextStyle(
                                                color: Colors.white,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    if (!widget.lockedMode)
                                      const PopupMenuItem(
                                        value: _ViewerAction.moveToLocked,
                                        child: Row(
                                          children: [
                                            Icon(
                                              Icons.lock,
                                              color: Colors.white,
                                              size: 19,
                                            ),
                                            SizedBox(width: 12),
                                            Text(
                                              'Move to Locked',
                                              style: TextStyle(
                                                color: Colors.white,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    if (widget.lockedMode)
                                      const PopupMenuItem(
                                        value: _ViewerAction.restore,
                                        child: Row(
                                          children: [
                                            Icon(
                                              Icons.drive_file_move_outline,
                                              color: Colors.white,
                                              size: 19,
                                            ),
                                            SizedBox(width: 12),
                                            Text(
                                              'Restore to Library',
                                              style: TextStyle(
                                                color: Colors.white,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    const PopupMenuItem(
                                      value: _ViewerAction.trash,
                                      child: Row(
                                        children: [
                                          Icon(
                                            Icons.delete_outline_rounded,
                                            color: Color(0xFFFFB9AA),
                                            size: 19,
                                          ),
                                          SizedBox(width: 12),
                                          Text(
                                            'Move to Trash',
                                            style: TextStyle(
                                              color: Colors.white,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      if (_seekFeedback != null)
                        Positioned(
                          left: _seekFeedback!.startsWith('+') ? null : 20,
                          right: _seekFeedback!.startsWith('+') ? 20 : null,
                          top: 0,
                          bottom: 0,
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 150),
                            child: Container(
                              key: ValueKey(_seekFeedback),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xB8000000),
                                borderRadius: BorderRadius.circular(24),
                              ),
                              child: Text(
                                _seekFeedback!,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (widget.previousAsset != null)
                        Positioned(
                          left: 18,
                          top: 0,
                          bottom: 0,
                          child: IgnorePointer(
                            ignoring: !_showHeader,
                            child: AnimatedOpacity(
                              opacity: _showHeader ? 1 : 0,
                              duration: const Duration(milliseconds: 180),
                              child: Center(
                                child: IconButton.filledTonal(
                                  tooltip: 'Previous photo',
                                  onPressed: () =>
                                      widget.onNavigate(widget.previousAsset!),
                                  style: IconButton.styleFrom(
                                    backgroundColor: const Color(0x5523262A),
                                    foregroundColor: Colors.white,
                                  ),
                                  icon: const Icon(Icons.chevron_left_rounded),
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (widget.nextAsset != null)
                        Positioned(
                          right: _showInfo ? 354 : 18,
                          top: 0,
                          bottom: 0,
                          child: IgnorePointer(
                            ignoring: !_showHeader,
                            child: AnimatedOpacity(
                              opacity: _showHeader ? 1 : 0,
                              duration: const Duration(milliseconds: 180),
                              child: Center(
                                child: IconButton.filledTonal(
                                  tooltip: 'Next photo',
                                  onPressed: () =>
                                      widget.onNavigate(widget.nextAsset!),
                                  style: IconButton.styleFrom(
                                    backgroundColor: const Color(0x5523262A),
                                    foregroundColor: Colors.white,
                                  ),
                                  icon: const Icon(Icons.chevron_right_rounded),
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (_isVideo)
                        Positioned(
                          left: (constraints.maxWidth - mediaSize.width) / 2,
                          bottom:
                              (constraints.maxHeight - mediaSize.height) / 2 +
                              8,
                          width: mediaSize.width,
                          child: IgnorePointer(
                            ignoring: !_hovered && _isPlaying,
                            child: AnimatedOpacity(
                              opacity: _hovered || !_isPlaying ? 1 : 0,
                              duration: const Duration(milliseconds: 180),
                              child: _VideoTimeline(
                                player: _player!,
                                isPlaying: _isPlaying,
                                onTogglePlayback: _togglePlayback,
                              ),
                            ),
                          ),
                        ),
                      if (!widget.lockedMode)
                        Positioned(
                          right: _showInfo ? 354 : 22,
                          bottom: 17,
                          child: TextButton.icon(
                            onPressed: widget.onAskAi,
                            icon: const Icon(
                              Icons.chat_bubble_outline,
                              size: 18,
                            ),
                            label: const Text('Ask AI about this item'),
                            style: TextButton.styleFrom(
                              foregroundColor: Colors.white,
                              backgroundColor: const Color(0x55000000),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                            ),
                          ),
                        ),
                      if (_showInfo)
                        Positioned(
                          top: 0,
                          right: 0,
                          bottom: 0,
                          width: 340,
                          child: Material(
                            color: const Color(0xFF191C20),
                            child: SafeArea(
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  19,
                                  12,
                                  19,
                                  18,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        const Expanded(
                                          child: Text(
                                            'Details',
                                            style: TextStyle(
                                              color: Color(0xFFE3E5E8),
                                              fontSize: 17,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                        IconButton(
                                          tooltip: 'Close info',
                                          onPressed: () =>
                                              setState(() => _showInfo = false),
                                          color: const Color(0xFF9AA0A6),
                                          icon: const Icon(Icons.close_rounded),
                                        ),
                                      ],
                                    ),
                                    const Divider(color: Color(0xFF30343A)),
                                    Expanded(
                                      child: ListView(
                                        primary: false,
                                        children: [
                                          Row(
                                            children: [
                                              Expanded(
                                                child: Text(
                                                  widget.asset.name,
                                                  style: const TextStyle(
                                                    color: Color(0xFFE3E5E8),
                                                    fontWeight: FontWeight.w600,
                                                    fontSize: 14,
                                                  ),
                                                ),
                                              ),
                                              if (!widget.lockedMode)
                                                IconButton(
                                                  tooltip: 'Rename',
                                                  onPressed: widget.onRename,
                                                  color: const Color(
                                                    0xFF9AA0A6,
                                                  ),
                                                  icon: const Icon(
                                                    Icons.edit_outlined,
                                                    size: 18,
                                                  ),
                                                ),
                                            ],
                                          ),
                                          _InfoLine(
                                            label: 'Path',
                                            value: widget.asset.path,
                                          ),
                                          _InfoLine(
                                            label: 'Resolution',
                                            value: _detailResolution,
                                          ),
                                          _InfoLine(
                                            label: 'File size',
                                            value: _formatBytes(
                                              widget.asset.size,
                                            ),
                                          ),
                                          _InfoLine(
                                            label: 'Date',
                                            value: _formatDate(
                                              widget.asset.modifiedAt,
                                            ),
                                          ),
                                          if (!widget.lockedMode)
                                            ValueListenableBuilder<
                                              Map<String, MediaAnalysis>
                                            >(
                                              valueListenable:
                                                  widget.analysisListenable,
                                              builder: (context, analyses, _) {
                                                final analysis =
                                                    analyses[widget
                                                        .asset
                                                        .path] ??
                                                    widget.analysis;
                                                return Column(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    const SizedBox(height: 17),
                                                    const Text(
                                                      'AI description',
                                                      style: TextStyle(
                                                        color: Color(
                                                          0xFFE3E5E8,
                                                        ),
                                                        fontWeight:
                                                            FontWeight.w600,
                                                      ),
                                                    ),
                                                    const SizedBox(height: 7),
                                                    Text(
                                                      analysis?.description ?? 'No local description available.',
                                                      style: const TextStyle(
                                                        color: Color(
                                                          0xFF9AA0A6,
                                                        ),
                                                        height: 1.45,
                                                        fontSize: 12,
                                                      ),
                                                    ),
                                                    for (final category in [
                                                      (
                                                        'Scene',
                                                        analysis?.sceneTags,
                                                      ),
                                                      (
                                                        'Subjects',
                                                        analysis?.subjectTags,
                                                      ),
                                                      (
                                                        'Pose',
                                                        analysis?.poseTags,
                                                      ),
                                                      (
                                                        'Clothing',
                                                        analysis?.clothingTags,
                                                      ),
                                                      (
                                                        'Expression',
                                                        analysis
                                                            ?.expressionTags,
                                                      ),
                                                      ('Tags', analysis?.tags),
                                                    ])
                                                      if (category
                                                              .$2
                                                              ?.isNotEmpty ??
                                                          false)
                                                        _InfoTags(
                                                          title: category.$1,
                                                          tags: category.$2!,
                                                        ),
                                                    if (analysis?.photorealismScore !=
                                                            null ||
                                                        analysis?.visualQualityScore !=
                                                            null) ...[
                                                      const SizedBox(
                                                        height: 14,
                                                      ),
                                                      const Text(
                                                        'Scores',
                                                        style: TextStyle(
                                                          color: Color(
                                                            0xFFE3E5E8,
                                                          ),
                                                          fontWeight:
                                                              FontWeight.w600,
                                                        ),
                                                      ),
                                                      if (analysis
                                                              ?.photorealismScore
                                                          case final score?)
                                                        _InfoLine(
                                                          label: 'Photorealism',
                                                          value: score
                                                              .toStringAsFixed(
                                                                2,
                                                              ),
                                                        ),
                                                      if (analysis
                                                              ?.visualQualityScore
                                                          case final score?)
                                                        _InfoLine(
                                                          label:
                                                              'Visual quality',
                                                          value: score
                                                              .toStringAsFixed(
                                                                2,
                                                              ),
                                                        ),
                                                    ],
                                                  ],
                                                );
                                              },
                                            ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _InfoLine extends StatelessWidget {
  const _InfoLine({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(color: Color(0xFF9AA0A6), fontSize: 11),
        ),
        const SizedBox(height: 3),
        SelectableText(
          value,
          style: const TextStyle(
            color: Color(0xFFE3E5E8),
            fontSize: 12,
            height: 1.35,
          ),
        ),
      ],
    ),
  );
}

class _InfoTags extends StatelessWidget {
  const _InfoTags({required this.title, required this.tags});

  final String title;
  final List<String> tags;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 14),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(
            color: Color(0xFFE3E5E8),
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 7),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final tag in tags)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                decoration: BoxDecoration(
                  color: const Color(0xFF23272D),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Text(
                  tag,
                  style: const TextStyle(
                    color: Color(0xFFCDD1D6),
                    fontSize: 11,
                  ),
                ),
              ),
          ],
        ),
      ],
    ),
  );
}

class _VideoTimeline extends StatelessWidget {
  const _VideoTimeline({
    required this.player,
    required this.isPlaying,
    required this.onTogglePlayback,
  });

  final Player player;
  final bool isPlaying;
  final VoidCallback onTogglePlayback;

  @override
  Widget build(BuildContext context) => StreamBuilder<Duration>(
    stream: player.stream.duration,
    initialData: player.state.duration,
    builder: (context, durationSnapshot) => StreamBuilder<Duration>(
      stream: player.stream.position,
      initialData: player.state.position,
      builder: (context, positionSnapshot) {
        final duration = durationSnapshot.data ?? player.state.duration;
        final position = positionSnapshot.data ?? player.state.position;
        final durationMs = duration.inMilliseconds;
        final progress = durationMs > 0
            ? (position.inMilliseconds / durationMs).clamp(0.0, 1.0)
            : 0.0;
        return Container(
          padding: const EdgeInsets.fromLTRB(10, 7, 12, 6),
          decoration: const BoxDecoration(color: Color(0xB8000000)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinearProgressIndicator(
                value: progress,
                minHeight: 2,
                backgroundColor: Colors.white30,
                valueColor: const AlwaysStoppedAnimation<Color>(Colors.white),
              ),
              const SizedBox(height: 5),
              Row(
                children: [
                  Semantics(
                    button: true,
                    label: isPlaying ? 'Pause video' : 'Play video',
                    child: Tooltip(
                      message: isPlaying ? 'Pause video' : 'Play video',
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: onTogglePlayback,
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox(
                            width: 28,
                            height: 24,
                            child: Center(
                              child: _PlaybackGlyph(isPlaying: isPlaying),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    _formatDuration(position),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  const Spacer(),
                  Text(
                    _formatDuration(duration),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    ),
  );
}

class _PlaybackGlyph extends StatelessWidget {
  const _PlaybackGlyph({required this.isPlaying});

  final bool isPlaying;

  @override
  Widget build(BuildContext context) => isPlaying
      ? const SizedBox(
          width: 14,
          height: 16,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [_PlaybackBar(), _PlaybackBar()],
          ),
        )
      : CustomPaint(size: const Size(14, 16), painter: _PlayGlyphPainter());
}

class _PlaybackBar extends StatelessWidget {
  const _PlaybackBar();

  @override
  Widget build(BuildContext context) => Container(
    width: 4,
    height: 15,
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(1.5),
    ),
  );
}

class _PlayGlyphPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(size.width * 0.18, size.height * 0.08)
      ..lineTo(size.width * 0.9, size.height * 0.5)
      ..lineTo(size.width * 0.18, size.height * 0.92)
      ..close();
    canvas.drawPath(path, Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(covariant _PlayGlyphPainter oldDelegate) => false;
}

class _MoreActionsIconPainter extends CustomPainter {
  const _MoreActionsIconPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = Colors.white;
    for (var index = 1; index <= 3; index++) {
      canvas.drawCircle(
        Offset(size.width / 2, size.height * index / 4),
        2,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MoreActionsIconPainter oldDelegate) => false;
}

class _ChatPanel extends StatelessWidget {
  const _ChatPanel({
    required this.messages,
    required this.attachments,
    required this.mediaAssets,
    required this.contextAsset,
    required this.controller,
    required this.scrollController,
    required this.sending,
    required this.onClose,
    required this.onAttach,
    required this.onSend,
    required this.onRemoveAttachment,
    required this.onClearContext,
    required this.onConfirmAction,
    required this.onCancelAction,
    required this.onOpenGenerated,
  });

  final List<_ChatMessage> messages;
  final List<String> attachments;
  final List<MediaAsset> mediaAssets;
  final MediaAsset? contextAsset;
  final TextEditingController controller;
  final ScrollController scrollController;
  final bool sending;
  final VoidCallback onClose;
  final VoidCallback onAttach;
  final VoidCallback onSend;
  final ValueChanged<String> onRemoveAttachment;
  final VoidCallback onClearContext;
  final ValueChanged<PendingMediaAction> onConfirmAction;
  final ValueChanged<PendingMediaAction> onCancelAction;
  final ValueChanged<MediaAsset> onOpenGenerated;

  @override
  Widget build(BuildContext context) {
    final panelWidth = math.min(460.0, MediaQuery.sizeOf(context).width - 28);
    final assetsByPath = {for (final asset in mediaAssets) asset.path: asset};
    return Container(
      width: panelWidth,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: const Color(0xFF202120),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: const Color(0xFF3B3D3B)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x22000000),
            blurRadius: 16,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Material(
        color: const Color(0xFF202120),
        child: Column(
          children: [
            SizedBox(
              height: 68,
              child: Padding(
                padding: const EdgeInsets.only(left: 20, right: 12),
                child: Row(
                  children: [
                    const Icon(
                      Icons.auto_awesome,
                      color: Color(0xFFD8DFD4),
                      size: 19,
                    ),
                    const SizedBox(width: 11),
                    const Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Gemini',
                            style: TextStyle(
                              color: Color(0xFFF2F2EF),
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          SizedBox(height: 2),
                          Text(
                            'Chat and image creation',
                            style: TextStyle(
                              color: Color(0xFF9A9D98),
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close AI chat',
                      onPressed: onClose,
                      color: const Color(0xFFB8BBB7),
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
                  ],
                ),
              ),
            ),
            const Divider(height: 1, color: Color(0xFF393B39)),
            Expanded(
              child: messages.isEmpty && !sending
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 34),
                        child: Text(
                          'Ask about your library or describe an image to create.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Color(0xFFA8ABA6),
                            fontSize: 13,
                            height: 1.5,
                          ),
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: scrollController,
                      primary: false,
                      padding: const EdgeInsets.fromLTRB(16, 18, 16, 14),
                      itemCount: messages.length + (sending ? 1 : 0),
                      itemBuilder: (context, index) {
                        if (index >= messages.length) {
                          return const Padding(
                            padding: EdgeInsets.only(top: 12, left: 3),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 1.8,
                                    color: Color(0xFFCFD1CD),
                                  ),
                                ),
                                SizedBox(width: 10),
                                Text(
                                  'Gemini is thinking…',
                                  style: TextStyle(
                                    color: Color(0xFFB1B4B0),
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          );
                        }
                        return _MessageBubble(
                          message: messages[index],
                          panelWidth: panelWidth,
                          assetsByPath: assetsByPath,
                          onConfirmAction: onConfirmAction,
                          onCancelAction: onCancelAction,
                          onOpenGenerated: onOpenGenerated,
                        );
                      },
                    ),
            ),
            if (contextAsset != null)
              _ContextChip(
                asset: contextAsset!,
                onClear: onClearContext,
                dark: true,
              ),
            if (attachments.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 9),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final path in attachments)
                        _AttachmentPreview(
                          path: path,
                          asset: assetsByPath[path],
                          onRemove: () => onRemoveAttachment(path),
                        ),
                    ],
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    decoration: BoxDecoration(
                      color: const Color(0xFF2A2B2A),
                      borderRadius: BorderRadius.circular(21),
                      border: Border.all(color: const Color(0xFF404240)),
                    ),
                    padding: const EdgeInsets.fromLTRB(15, 11, 9, 7),
                    child: Column(
                      children: [
                        Focus(
                          onKeyEvent: (node, event) {
                            if (event is! KeyDownEvent ||
                                (event.logicalKey != LogicalKeyboardKey.enter &&
                                    event.logicalKey !=
                                        LogicalKeyboardKey.numpadEnter)) {
                              return KeyEventResult.ignored;
                            }
                            if (HardwareKeyboard.instance.isShiftPressed) {
                              final value = controller.value;
                              final start = value.selection.isValid
                                  ? value.selection.start
                                  : value.text.length;
                              final end = value.selection.isValid
                                  ? value.selection.end
                                  : value.text.length;
                              final text = value.text.replaceRange(
                                start,
                                end,
                                '\n',
                              );
                              controller.value = TextEditingValue(
                                text: text,
                                selection: TextSelection.collapsed(
                                  offset: start + 1,
                                ),
                              );
                              return KeyEventResult.handled;
                            }
                            onSend();
                            return KeyEventResult.handled;
                          },
                          child: TextField(
                            controller: controller,
                            minLines: 1,
                            maxLines: 5,
                            keyboardType: TextInputType.multiline,
                            textInputAction: TextInputAction.newline,
                            textCapitalization: TextCapitalization.sentences,
                            style: const TextStyle(
                              color: Color(0xFFF1F1EF),
                              fontSize: 14,
                              height: 1.4,
                            ),
                            decoration: const InputDecoration(
                              hintText: 'Ask anything or create an image…',
                              hintStyle: TextStyle(
                                color: Color(0xFF9A9D98),
                                fontSize: 13,
                              ),
                              border: InputBorder.none,
                              isDense: true,
                              contentPadding: EdgeInsets.zero,
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            IconButton(
                              tooltip: 'Attach photos or videos',
                              onPressed: onAttach,
                              visualDensity: VisualDensity.compact,
                              color: const Color(0xFFD0D2CE),
                              icon: const Icon(Icons.add_rounded, size: 22),
                            ),
                            const Expanded(
                              child: Text(
                                'Media stays in its original folder',
                                style: TextStyle(
                                  color: Color(0xFF999C97),
                                  fontSize: 10,
                                ),
                              ),
                            ),
                            IconButton.filled(
                              tooltip: 'Send',
                              onPressed: sending ? null : onSend,
                              style: IconButton.styleFrom(
                                backgroundColor: const Color(0xFFD5D7D2),
                                foregroundColor: const Color(0xFF202120),
                                disabledBackgroundColor: const Color(
                                  0xFF777A76,
                                ),
                              ),
                              icon: const Icon(
                                Icons.arrow_upward_rounded,
                                size: 18,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ContextChip extends StatelessWidget {
  const _ContextChip({
    required this.asset,
    required this.onClear,
    this.dark = false,
  });

  final MediaAsset asset;
  final VoidCallback onClear;
  final bool dark;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
    child: Container(
      padding: const EdgeInsets.only(left: 10, right: 4),
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF2C302C) : const Color(0xFFEDF1EB),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(
            Icons.image_outlined,
            size: 16,
            color: dark ? const Color(0xFFCED8CB) : _green,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              'Selected: ${asset.name}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: dark ? const Color(0xFFD8DAD6) : _green,
              ),
            ),
          ),
          IconButton(
            onPressed: onClear,
            color: dark ? const Color(0xFFB5B8B3) : _muted,
            icon: const Icon(Icons.close, size: 15),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    ),
  );
}

class _AttachmentPreview extends StatelessWidget {
  const _AttachmentPreview({
    required this.path,
    required this.onRemove,
    this.asset,
    this.removable = true,
  });

  final String path;
  final VoidCallback onRemove;
  final MediaAsset? asset;
  final bool removable;

  @override
  Widget build(BuildContext context) {
    final isVideo = MediaAsset.kindForPath(path) == MediaKind.video;
    return SizedBox(
      width: 70,
      height: 66,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: asset != null
                ? _TileMedia(asset: asset!)
                : isVideo
                ? const ColoredBox(
                    color: Color(0xFF343634),
                    child: Icon(
                      Icons.play_circle_outline_rounded,
                      color: Color(0xFFE0E2DE),
                      size: 27,
                    ),
                  )
                : Image.file(
                    File(path),
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => const ColoredBox(
                      color: Color(0xFF343634),
                      child: Icon(
                        Icons.broken_image_outlined,
                        color: Color(0xFFBFC2BC),
                      ),
                    ),
                  ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: DecoratedBox(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Color(0xB8000000)],
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(5, 10, 4, 4),
                child: Text(
                  p.basename(path),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 9,
                    height: 1.1,
                  ),
                ),
              ),
            ),
          ),
          if (removable)
            Positioned(
              top: 2,
              right: 2,
              child: GestureDetector(
                onTap: onRemove,
                child: Container(
                  width: 20,
                  height: 20,
                  decoration: const BoxDecoration(
                    color: Color(0xB8000000),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.close_rounded,
                    color: Colors.white,
                    size: 13,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    required this.panelWidth,
    required this.assetsByPath,
    required this.onConfirmAction,
    required this.onCancelAction,
    required this.onOpenGenerated,
  });

  final _ChatMessage message;
  final double panelWidth;
  final Map<String, MediaAsset> assetsByPath;
  final ValueChanged<PendingMediaAction> onConfirmAction;
  final ValueChanged<PendingMediaAction> onCancelAction;
  final ValueChanged<MediaAsset> onOpenGenerated;

  @override
  Widget build(BuildContext context) {
    final user = message.role == 'user';
    const textColor = Color(0xFFE9EAE7);
    const mutedColor = Color(0xFFB5B8B3);
    final body = MarkdownBody(
      data: message.text,
      selectable: true,
      styleSheet: MarkdownStyleSheet(
        p: const TextStyle(fontSize: 13, height: 1.45, color: textColor),
        h1: const TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w700,
          color: textColor,
        ),
        h2: const TextStyle(
          fontSize: 17,
          fontWeight: FontWeight.w700,
          color: textColor,
        ),
        h3: const TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w700,
          color: textColor,
        ),
        listBullet: const TextStyle(fontSize: 13, color: textColor),
        code: const TextStyle(
          fontFamily: 'monospace',
          color: Color(0xFFE4E6E1),
          backgroundColor: Color(0xFF343634),
        ),
      ),
    );

    if (user) {
      return Align(
        alignment: Alignment.centerRight,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (message.attachments.isNotEmpty) ...[
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: panelWidth - 32),
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 7,
                    runSpacing: 7,
                    children: [
                      for (final path in message.attachments)
                        _AttachmentPreview(
                          path: path,
                          asset: assetsByPath[path],
                          onRemove: () {},
                          removable: false,
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 7),
              ],
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: panelWidth * .68),
                child: IntrinsicWidth(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 7,
                    ),
                    decoration: const BoxDecoration(
                      color: Color(0xFF393B39),
                      borderRadius: BorderRadius.only(
                        topLeft: Radius.circular(18),
                        topRight: Radius.circular(18),
                        bottomLeft: Radius.circular(18),
                        bottomRight: Radius.circular(5),
                      ),
                    ),
                    child: body,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Align(
      alignment: Alignment.centerLeft,
      child: SizedBox(
        width: panelWidth - 32,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              body,
              if (message.generated != null) ...[
                const SizedBox(height: 10),
                GestureDetector(
                  onTap: () => onOpenGenerated(message.generated!),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Image.file(
                      File(message.generated!.path),
                      height: 175,
                      width: 285,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => const SizedBox(
                        height: 80,
                        child: Center(
                          child: Icon(
                            Icons.broken_image_outlined,
                            color: mutedColor,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  message.generated!.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 10, color: mutedColor),
                ),
              ],
              if (message.action case final action?) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    TextButton(
                      onPressed: () => onCancelAction(action),
                      style: TextButton.styleFrom(
                        foregroundColor: const Color(0xFFD3D5D1),
                      ),
                      child: const Text('Cancel'),
                    ),
                    const SizedBox(width: 6),
                    FilledButton.icon(
                      onPressed: () => onConfirmAction(action),
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFFD5D7D2),
                        foregroundColor: const Color(0xFF202120),
                      ),
                      icon: Icon(
                        action.trash
                            ? Icons.delete_outline_rounded
                            : Icons.edit_outlined,
                        size: 19,
                      ),
                      label: const Text('Confirm'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog({required this.library, required this.onError});

  final LocalLibrary library;
  final ValueChanged<String> onError;

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  final _controller = TextEditingController();
  List<String> _keys = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final keys = await widget.library.readApiKeys();
      if (mounted) {
        setState(() {
          _keys = keys;
          _loading = false;
        });
      }
    } catch (error) {
      widget.onError('Could not read Gemini settings: $error');
      if (mounted) {
        setState(() {
          _error = '$error';
          _loading = false;
        });
      }
    }
  }

  Future<void> _addKeys() async {
    final incoming = _controller.text
        .split(RegExp(r'[\r\n,]'))
        .map((key) => key.trim())
        .where((key) => key.isNotEmpty);
    final updated = [..._keys];
    for (final key in incoming) {
      if (key.length > 512) {
        setState(() => _error = 'One API key exceeds the supported length.');
        return;
      }
      if (!updated.contains(key)) updated.add(key);
    }
    try {
      await widget.library.saveApiKeys(updated);
      if (mounted) {
        setState(() {
          _keys = updated;
          _controller.clear();
          _error = null;
        });
      }
    } catch (error) {
      widget.onError('Could not save Gemini settings: $error');
      if (mounted) setState(() => _error = '$error');
    }
  }

  Future<void> _removeKey(int index) async {
    final updated = [..._keys]..removeAt(index);
    try {
      await widget.library.saveApiKeys(updated);
      if (mounted) setState(() => _keys = updated);
    } catch (error) {
      widget.onError('Could not update Gemini settings: $error');
      if (mounted) setState(() => _error = '$error');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Gemini settings'),
    content: SizedBox(
      width: 530,
      child: _loading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
              primary: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'AI is optional. API keys stay in your local Gallery config with owner-only permissions.',
                    style: TextStyle(color: _muted, height: 1.5),
                  ),
                  const SizedBox(height: 19),
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Configured API keys',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Text(
                        '${_keys.length}',
                        style: const TextStyle(color: _muted),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  if (_keys.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        'No API keys added.',
                        style: TextStyle(color: _muted),
                      ),
                    )
                  else
                    for (var index = 0; index < _keys.length; index++)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        leading: const Icon(Icons.key_outlined, size: 19),
                        title: Text('Gemini API key ${index + 1}'),
                        subtitle: Text(
                          '••••••${_keys[index].substring(_keys[index].length > 6 ? _keys[index].length - 6 : 0)}',
                        ),
                        trailing: IconButton(
                          tooltip: 'Remove key',
                          onPressed: () => _removeKey(index),
                          style: IconButton.styleFrom(
                            foregroundColor: Theme.of(context)
                                .colorScheme
                                .error,
                          ),
                          icon: const Icon(
                            Icons.delete_outline_rounded,
                            size: 19,
                          ),
                        ),
                      ),
                  const SizedBox(height: 13),
                  TextField(
                    controller: _controller,
                    minLines: 2,
                    maxLines: 4,
                    onChanged: (_) => setState(() {}),
                    obscureText: false,
                    decoration: const InputDecoration(
                      labelText: 'Add API keys',
                      hintText: 'One key per line',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: 11),
                  const Text(
                    'Chat: gemini-3.5-flash-lite · Image generation: gemini-nano-banana-2.1. Gallery tries another key after authentication, rate-limit, network, timeout, or server errors.',
                    style: TextStyle(color: _muted, fontSize: 12, height: 1.45),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'With an API key configured, Gallery analyzes new or changed library items in the background. Each photo, or three frames sampled across each video, is sent to Gemini for a description and tags; suggested filenames are applied automatically. This uses Gemini API quota and may incur charges. Media is used for inference, not model training.',
                    style: TextStyle(color: _muted, fontSize: 12, height: 1.45),
                  ),
                ],
              ),
            ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Done'),
      ),
      if (!_loading)
        FilledButton(
          onPressed: _controller.text.trim().isEmpty ? null : _addKeys,
          child: const Text('Add keys'),
        ),
    ],
  );
}

String _formatBytes(int bytes) {
  if (bytes < 1024 * 1024) return '${(bytes / 1024).round()} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String _formatDate(DateTime date) =>
    '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

String _formatDuration(Duration duration) {
  final minutes = duration.inMinutes.toString().padLeft(2, '0');
  final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
  return '$minutes:$seconds';
}

String _formatThumbnailDuration(Duration duration) {
  final totalSeconds = duration.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds ~/ 60) % 60;
  final seconds = totalSeconds % 60;
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

class _PadlockPainter extends CustomPainter {
  const _PadlockPainter({required this.color, required this.unlocked});
  final Color color;
  final bool unlocked;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.7
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final w = size.width;
    final h = size.height;
    final body = RRect.fromRectAndRadius(
      Rect.fromLTWH(w * 0.18, h * 0.46, w * 0.64, h * 0.44),
      const Radius.circular(3.5),
    );
    canvas.drawRRect(body, stroke);
    final shackle = Path();
    if (unlocked) {
      shackle
        ..moveTo(w * 0.32, h * 0.46)
        ..lineTo(w * 0.32, h * 0.25)
        ..arcToPoint(
          Offset(w * 0.68, h * 0.25),
          radius: Radius.circular(w * 0.18),
        )
        ..lineTo(w * 0.68, h * 0.33);
    } else {
      shackle
        ..moveTo(w * 0.32, h * 0.46)
        ..lineTo(w * 0.32, h * 0.31)
        ..arcToPoint(
          Offset(w * 0.68, h * 0.31),
          radius: Radius.circular(w * 0.18),
        )
        ..lineTo(w * 0.68, h * 0.46);
    }
    canvas.drawPath(shackle, stroke);
    canvas.drawCircle(
      Offset(w * 0.5, h * 0.68),
      1.4,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill,
    );
  }

  @override
  bool shouldRepaint(_PadlockPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.unlocked != unlocked;
}
