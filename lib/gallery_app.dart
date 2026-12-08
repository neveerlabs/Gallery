import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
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
const _line = Color(0xFFE7E8E3);
const _paper = Color(0xFFFAFAF8);
const _green = Color(0xFF456C4B);

class GalleryApp extends StatelessWidget {
  const GalleryApp({super.key, this.library, this.chatStore});

  final LocalLibrary? library;
  final ChatStore? chatStore;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Gallery',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      useMaterial3: true,
      visualDensity: VisualDensity.compact,
      colorScheme: ColorScheme.fromSeed(
        seedColor: _green,
        surface: _paper,
        brightness: Brightness.light,
      ),
      scaffoldBackgroundColor: const Color(0xFFF4F5F1),
      fontFamily: null,
      textTheme: ThemeData.light().textTheme.apply(
        bodyColor: _ink,
        displayColor: _ink,
      ),
      snackBarTheme: const SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
      ),
    ),
    home: GalleryHome(library: library, chatStore: chatStore),
  );
}

class GalleryHome extends StatefulWidget {
  const GalleryHome({super.key, this.library, this.chatStore});

  final LocalLibrary? library;
  final ChatStore? chatStore;

  @override
  State<GalleryHome> createState() => _GalleryHomeState();
}

class _GalleryHomeState extends State<GalleryHome> {
  late final _library = widget.library ?? LocalLibrary();
  late final _chatStore = widget.chatStore ?? ChatStore();
  late final _gemini = GeminiService(_library, chatStore: _chatStore);
  final _searchController = TextEditingController();
  final _chatController = TextEditingController();
  final _chatScrollController = ScrollController();
  final _favorites = <String>{};
  final _messages = <_ChatMessage>[];
  final _attachments = <String>[];
  String? _root;
  MediaAsset? _chatContext;
  List<MediaAsset> _assets = [];
  bool _loading = true;
  bool _scanning = false;
  bool _scanQueued = false;
  bool _chatOpen = false;
  bool _chatLoaded = false;
  bool _sending = false;
  bool _analysisRunning = false;
  int _analysisCompleted = 0;
  int _analysisFailed = 0;
  String? _analysisCurrentName;
  String? _analysisLastError;
  int _cachedKeyCount = 0;
  final Queue<({MediaAsset asset, String root})> _analysisQueue = Queue();
  final Set<String> _analysisQueuedPaths = {};
  StreamSubscription<FileSystemEvent>? _folderWatcher;
  Timer? _folderDebounce;
  Future<void>? _chatLoadFuture;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  @override
  void dispose() {
    _folderWatcher?.cancel();
    _folderDebounce?.cancel();
    _searchController.dispose();
    _chatController.dispose();
    _chatScrollController.dispose();
    super.dispose();
  }

  Future<void> _initialize() async {
    try {
      final root = await _library.readRoot();
      final keys = await _library.readApiKeys();
      var assets = <MediaAsset>[];
      if (root != null) {
        assets = await _library.scan(root);
        if (mounted) setState(() => _assets = assets);
      }
      if (mounted) {
        setState(() {
          _root = root;
          _cachedKeyCount = keys.length;
          _loading = false;
        });
        if (root != null) {
          _startFolderWatcher(root);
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
      _showError('Could not open Gallery settings: $error');
    }
  }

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
        .where(
          (asset) =>
              query.isEmpty ||
              asset.name.toLowerCase().contains(query) ||
              asset.path.toLowerCase().contains(query),
        )
        .toList(growable: false);
  }

  void _startFolderWatcher(String root) {
    _folderWatcher?.cancel();
    _folderWatcher = Directory(root)
        .watch(recursive: true)
        .listen(
          (_) {
            _folderDebounce?.cancel();
            _folderDebounce = Timer(const Duration(milliseconds: 500), () {
              if (mounted && !_scanning) _scan();
            });
          },
          onError: (Object error) {
            _showError('Could not watch this folder: $error');
          },
        );
  }

  Future<void> _chooseRoot() async {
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
        _scanning = true;
      });
      await _scan();
    } catch (error) {
      _showError('Could not choose that folder: $error');
    }
  }

  Future<void> _scan() async {
    final root = _root;
    if (root == null) return;
    if (_scanning) {
      _scanQueued = true;
      return;
    }
    setState(() => _scanning = true);
    try {
      final assets = await _library.scan(root);
      if (!mounted) return;
      setState(() {
        _assets = assets;
        _scanning = false;
      });
      unawaited(_queueMediaAnalysis(root, assets));
    } catch (error) {
      if (!mounted) return;
      setState(() => _scanning = false);
      _showError('Could not scan this folder: $error');
    } finally {
      if (mounted && _scanQueued) {
        _scanQueued = false;
        _scan();
      }
    }
  }

  Future<void> _addMedia() async {
    final root = _root;
    if (root == null) {
      await _chooseRoot();
      return;
    }
    try {
      final result = await FilePicker.pickFiles(
        dialogTitle: 'Add photos and videos to Gallery',
        type: FileType.custom,
        allowedExtensions: [
          ...MediaAsset.imageExtensions,
          ...MediaAsset.videoExtensions,
        ],
      );
      final paths = result
          .map((file) => file.path)
          .whereType<String>()
          .toList();
      if (paths.isEmpty) return;
      final imported = await _library.importFiles(root, paths);
      await _scan();
      if (mounted) {
        _showMessage('${imported.length} media item(s) added.');
      }
    } catch (error) {
      _showError('Could not add media: $error');
    }
  }

  Future<void> _openSettings() async {
    await showDialog<void>(
      context: context,
      builder: (context) => _SettingsDialog(library: _library),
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
          _analysisCompleted = 0;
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
      if (mounted) setState(() => _analysisCurrentName = asset.name);
      try {
        final analysis = await _gemini.analyzeMedia(asset);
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
            setState(() {
              _assets = _assets
                  .map((item) => item.path == asset.path ? renamed : item)
                  .toList(growable: false);
              if (_favorites.remove(asset.path)) {
                _favorites.add(renamed.path);
              }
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
          }
        }
      } catch (error) {
        _analysisFailed++;
        _analysisLastError = '$error';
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
            _analysisCompleted++;
            _analysisCurrentName = null;
          });
        }
      }
    }
    if (!mounted) return;
    final failed = _analysisFailed;
    final error = _analysisLastError;
    setState(() => _analysisRunning = false);
    if (failed > 0) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              'Background AI analysis: ${_analysisCompleted - failed} succeeded, $failed failed. First error: $error',
            ),
            action: SnackBarAction(
              label: 'Retry failed',
              onPressed: _retryFailedMediaAnalysis,
            ),
          ),
        );
    }
  }

  void _retryFailedMediaAnalysis() {
    final root = _root;
    if (root != null) {
      unawaited(_queueMediaAnalysis(root, _assets, retryFailed: true));
    }
  }

  Future<void> _openViewer(MediaAsset asset) async {
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black87,
      builder: (context) => _MediaViewer(
        asset: asset,
        favorite: _favorites.contains(asset.path),
        onFavorite: () {
          setState(() {
            if (!_favorites.add(asset.path)) _favorites.remove(asset.path);
          });
        },
        onRename: () async {
          Navigator.of(context).pop();
          await _rename(asset);
        },
        onTrash: () async {
          Navigator.of(context).pop();
          await _trash(asset);
        },
        onAskAi: () {
          setState(() {
            _chatContext = asset;
            _chatOpen = true;
          });
          _loadChatHistory();
          Navigator.of(context).pop();
        },
      ),
    );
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
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Rename'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || _root == null) return;
    try {
      final renamed = await _library.rename(asset, name, _root!);
      setState(() {
        _assets = _assets
            .map((item) => item.path == asset.path ? renamed : item)
            .toList();
      });
      _showMessage('Media renamed.');
    } catch (error) {
      _showError('Could not rename media: $error');
    }
  }

  Future<void> _trash(MediaAsset asset) async {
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
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Move to Trash'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await _library.moveToTrash(asset);
      setState(() {
        _assets.removeWhere((item) => item.path == asset.path);
        _favorites.remove(asset.path);
      });
      _showMessage('Moved to Trash.');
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
      _scrollChatToEnd();
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _applyAiAction(PendingMediaAction action) async {
    try {
      if (action.trash) {
        await _library.moveToTrash(action.asset);
        setState(() {
          _assets.removeWhere((item) => item.path == action.asset.path);
          _favorites.remove(action.asset.path);
        });
      } else {
        final renamed = await _library.rename(
          action.asset,
          action.newName!,
          _root!,
        );
        setState(() {
          _assets = _assets
              .map((item) => item.path == action.asset.path ? renamed : item)
              .toList();
        });
      }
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
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _showError(String message) => _showMessage(message);

  @override
  Widget build(BuildContext context) {
    final results = _filteredAssets;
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
                      Column(
                        children: [
                          _TopBar(
                            root: _root,
                            searchController: _searchController,
                            searchFocus: _searchFocus,
                            onSearchChanged: () => setState(() {}),
                            onChooseRoot: _chooseRoot,
                            onSettings: _openSettings,
                          ),
                          Expanded(
                            child: _root == null
                                ? _Welcome(
                                    onChooseFolder: _chooseRoot,
                                    onAddMedia: _addMedia,
                                  )
                                : results.isEmpty
                                ? _EmptyLibrary(
                                    searching:
                                        _searchController.text.isNotEmpty,
                                    onAddMedia: _addMedia,
                                    onRefresh: _scan,
                                  )
                                : _MediaGrid(
                                    assets: results,
                                    favorites: _favorites,
                                    onOpen: _openViewer,
                                    onToggleFavorite: (asset) {
                                      setState(() {
                                        if (!_favorites.add(asset.path)) {
                                          _favorites.remove(asset.path);
                                        }
                                      });
                                    },
                                  ),
                          ),
                        ],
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
                      if (_analysisRunning)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: const Tooltip(
                            message: 'AI is analyzing your media',
                            child: _MediaAnalysisProgress(),
                          ),
                        ),
                      if (!_chatOpen)
                        Positioned(
                          right: 22,
                          bottom: 22,
                          child: FloatingActionButton.extended(
                            onPressed: () {
                              setState(() => _chatOpen = true);
                              _loadChatHistory();
                            },
                            icon: const Icon(Icons.auto_awesome),
                            label: const Text('Gemini'),
                            backgroundColor: _ink,
                            foregroundColor: Colors.white,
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

class _MediaAnalysisProgress extends StatelessWidget {
  const _MediaAnalysisProgress();

  @override
  Widget build(BuildContext context) =>
      const SizedBox(height: 2, child: LinearProgressIndicator(minHeight: 2));
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.root,
    required this.searchController,
    required this.searchFocus,
    required this.onSearchChanged,
    required this.onChooseRoot,
    required this.onSettings,
  });

  final String? root;
  final TextEditingController searchController;
  final FocusNode searchFocus;
  final VoidCallback onSearchChanged;
  final VoidCallback onChooseRoot;
  final VoidCallback onSettings;

  @override
  Widget build(BuildContext context) => Container(
    height: 68,
    decoration: const BoxDecoration(
      color: _paper,
      border: Border(bottom: BorderSide(color: _line)),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 24),
    child: Row(
      children: [
        Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Gallery',
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                fontSize: 20,
                fontWeight: FontWeight.w600,
                letterSpacing: -.5,
              ),
            ),
            if (root != null)
              Text(
                p.basename(root!),
                style: const TextStyle(fontSize: 12, color: _muted),
                overflow: TextOverflow.ellipsis,
              ),
          ],
        ),
        const Spacer(),
        SizedBox(
          width: 220,
          child: TextField(
            controller: searchController,
            focusNode: searchFocus,
            onChanged: (_) => onSearchChanged(),
            decoration: InputDecoration(
              hintText: 'Search',
              hintStyle: const TextStyle(fontSize: 13, color: _muted),
              prefixIcon: const Icon(Icons.search_rounded, size: 20),
              suffixIcon: searchController.text.isEmpty
                  ? null
                  : IconButton(
                      onPressed: () {
                        searchController.clear();
                        onSearchChanged();
                      },
                      icon: const Icon(Icons.close, size: 17),
                    ),
              filled: false,
              border: InputBorder.none,
              contentPadding: const EdgeInsets.symmetric(vertical: 13),
            ),
          ),
        ),
        const SizedBox(width: 16),
        IconButton(
          tooltip: root == null ? 'Choose folder' : 'Change folder',
          onPressed: onChooseRoot,
          icon: const Icon(Icons.folder_outlined),
        ),
        IconButton(
          tooltip: 'Settings',
          onPressed: onSettings,
          icon: const Icon(Icons.settings_outlined),
        ),
      ],
    ),
  );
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
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _TileMedia(asset: asset),
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: DecoratedBox(
                            decoration: const BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [Colors.transparent, Color(0xD9000000)],
                              ),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(9, 24, 9, 9),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    asset.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${asset.kind == MediaKind.video ? 'Video' : 'Photo'} · ${_formatBytes(asset.size)}',
                                    style: const TextStyle(
                                      color: Colors.white70,
                                      fontSize: 9,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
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
          const Text(
            'Choose one folder on this device to build your personal photo and video library.',
            textAlign: TextAlign.center,
            style: TextStyle(color: _muted, fontSize: 15, height: 1.55),
          ),
          const SizedBox(height: 27),
          TextButton.icon(
            onPressed: onChooseFolder,
            icon: const Icon(Icons.folder_open_outlined),
            label: const Text('Choose media folder'),
            style: TextButton.styleFrom(foregroundColor: _green),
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
          color: const Color(0xFFADB2AA),
        ),
        const SizedBox(height: 16),
        Text(
          searching
              ? 'No media matches your search.'
              : 'No media in this folder yet.',
          style: const TextStyle(fontSize: 17, color: _muted),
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

class _MediaGrid extends StatelessWidget {
  const _MediaGrid({
    required this.assets,
    required this.favorites,
    required this.onOpen,
    required this.onToggleFavorite,
  });

  final List<MediaAsset> assets;
  final Set<String> favorites;
  final ValueChanged<MediaAsset> onOpen;
  final ValueChanged<MediaAsset> onToggleFavorite;

  @override
  Widget build(BuildContext context) => GridView.builder(
    padding: const EdgeInsets.all(7),
    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: 280,
      mainAxisExtent: 210,
      mainAxisSpacing: 4,
      crossAxisSpacing: 4,
    ),
    itemCount: assets.length,
    itemBuilder: (context, index) {
      final asset = assets[index];
      return _MediaTile(
        asset: asset,
        favorite: favorites.contains(asset.path),
        onOpen: () => onOpen(asset),
        onFavorite: () => onToggleFavorite(asset),
      );
    },
  );
}

class _MediaTile extends StatefulWidget {
  const _MediaTile({
    required this.asset,
    required this.favorite,
    required this.onOpen,
    required this.onFavorite,
  });

  final MediaAsset asset;
  final bool favorite;
  final VoidCallback onOpen;
  final VoidCallback onFavorite;

  @override
  State<_MediaTile> createState() => _MediaTileState();
}

class _MediaTileState extends State<_MediaTile> {
  var _hovered = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => _hovered = true),
    onExit: (_) => setState(() => _hovered = false),
    child: GestureDetector(
      onTap: widget.onOpen,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _TileMedia(asset: widget.asset),
          Positioned(
            top: 10,
            right: 10,
            child: AnimatedOpacity(
              opacity: _hovered || widget.favorite ? 1 : 0,
              duration: const Duration(milliseconds: 130),
              child: IconButton(
                onPressed: widget.onFavorite,
                tooltip: widget.favorite ? 'Remove favorite' : 'Add favorite',
                style: IconButton.styleFrom(
                  backgroundColor: Colors.black38,
                  foregroundColor: widget.favorite
                      ? const Color(0xFFFFD1C9)
                      : Colors.white,
                ),
                icon: Icon(
                  widget.favorite
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  size: 20,
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: IgnorePointer(
              child: Container(
                padding: const EdgeInsets.fromLTRB(14, 33, 14, 12),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Color(0xC9000000)],
                  ),
                ),
                child: Row(
                  children: [
                    if (widget.asset.kind == MediaKind.video)
                      const Padding(
                        padding: EdgeInsets.only(right: 7),
                        child: Icon(
                          Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 17,
                        ),
                      ),
                    Expanded(
                      child: Text(
                        widget.asset.name,
                        overflow: TextOverflow.ellipsis,
                        maxLines: 1,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    if (widget.asset.kind == MediaKind.generated)
                      const Padding(
                        padding: EdgeInsets.only(left: 7),
                        child: Icon(
                          Icons.auto_awesome,
                          color: Colors.white70,
                          size: 14,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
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
  late final Future<String?> _thumbnail = LocalLibrary().videoThumbnail(
    widget.asset,
  );

  @override
  Widget build(BuildContext context) {
    final asset = widget.asset;
    if (asset.kind == MediaKind.video) {
      return FutureBuilder<String?>(
        future: _thumbnail,
        builder: (context, snapshot) {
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
                if (snapshot.data == null)
                  Center(
                    child: Icon(
                      Icons.movie_outlined,
                      size: 44,
                      color: Colors.white.withValues(alpha: .55),
                    ),
                  ),
                const Center(
                  child: Icon(
                    Icons.play_circle_fill_rounded,
                    size: 52,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
          );
        },
      );
    }
    return Image.file(
      File(asset.path),
      fit: BoxFit.cover,
      cacheWidth: 840,
      errorBuilder: (_, _, _) => Container(
        color: const Color(0xFFE7E8E3),
        child: const Center(
          child: Icon(Icons.broken_image_outlined, color: _muted, size: 35),
        ),
      ),
    );
  }
}

class _MediaViewer extends StatefulWidget {
  const _MediaViewer({
    required this.asset,
    required this.favorite,
    required this.onFavorite,
    required this.onRename,
    required this.onTrash,
    required this.onAskAi,
  });

  final MediaAsset asset;
  final bool favorite;
  final VoidCallback onFavorite;
  final VoidCallback onRename;
  final VoidCallback onTrash;
  final VoidCallback onAskAi;

  @override
  State<_MediaViewer> createState() => _MediaViewerState();
}

enum _ViewerAction { favorite, rename, trash }

class _MediaViewerState extends State<_MediaViewer> {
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
  bool _hovered = false;
  bool _hoveringHeader = false;

  bool get _isVideo => widget.asset.kind == MediaKind.video;

  bool get _showHeader => _hovered || _hoveringHeader;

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
      case LogicalKeyboardKey.escape:
        Navigator.of(context).pop();
        return KeyEventResult.handled;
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
        break;
      case LogicalKeyboardKey.arrowLeft:
        if (_isVideo) {
          _seekBy(const Duration(seconds: -5), label: '-5 sec');
          return KeyEventResult.handled;
        }
        break;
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
        event.localPosition.dy <= 58 &&
        (event.localPosition.dx <= 58 ||
            event.localPosition.dx >= _stageSize.width - 58);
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
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  void _handleAction(_ViewerAction action) {
    switch (action) {
      case _ViewerAction.favorite:
        widget.onFavorite();
        break;
      case _ViewerAction.rename:
        widget.onRename();
        break;
      case _ViewerAction.trash:
        widget.onTrash();
        break;
    }
  }

  @override
  Widget build(BuildContext context) => Focus(
    autofocus: true,
    onKeyEvent: _handleKeyEvent,
    child: Dialog.fullscreen(
      backgroundColor: const Color(0xFF171917),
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
              _stageSize = Size(constraints.maxWidth, constraints.maxHeight);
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
                                crossAxisAlignment: CrossAxisAlignment.start,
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
                              onSelected: _handleAction,
                              child: Container(
                                width: 42,
                                height: 42,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: const Color(0x66000000),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: Colors.white54,
                                    width: 1,
                                  ),
                                ),
                                child: const _DropdownChevron(),
                              ),
                              itemBuilder: (context) => [
                                PopupMenuItem(
                                  value: _ViewerAction.favorite,
                                  child: Row(
                                    children: [
                                      Icon(
                                        widget.favorite
                                            ? Icons.favorite_rounded
                                            : Icons.favorite_border_rounded,
                                        color: widget.favorite
                                            ? const Color(0xFFFFBBAE)
                                            : Colors.white,
                                        size: 19,
                                      ),
                                      const SizedBox(width: 12),
                                      Text(
                                        widget.favorite
                                            ? 'Remove favorite'
                                            : 'Add favorite',
                                        style: const TextStyle(
                                          color: Colors.white,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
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
                                        style: TextStyle(color: Colors.white),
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
                                        style: TextStyle(color: Colors.white),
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
                  if (_isVideo)
                    Positioned(
                      left: (constraints.maxWidth - mediaSize.width) / 2,
                      bottom:
                          (constraints.maxHeight - mediaSize.height) / 2 + 8,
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
                  Positioned(
                    right: 22,
                    bottom: 17,
                    child: TextButton.icon(
                      onPressed: widget.onAskAi,
                      icon: const Icon(Icons.chat_bubble_outline, size: 18),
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
                ],
              );
            },
          ),
        ),
      ),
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

class _DropdownChevron extends StatelessWidget {
  const _DropdownChevron();

  @override
  Widget build(BuildContext context) =>
      CustomPaint(size: const Size(16, 10), painter: _DropdownChevronPainter());
}

class _DropdownChevronPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(size.width * 0.18, size.height * 0.28)
      ..lineTo(size.width * 0.5, size.height * 0.7)
      ..lineTo(size.width * 0.82, size.height * 0.28);
    canvas.drawPath(
      path,
      Paint()
        ..color = Colors.white
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _DropdownChevronPainter oldDelegate) => false;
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
            color: Color(0x40000000),
            blurRadius: 28,
            offset: Offset(0, 10),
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
                    FilledButton(
                      onPressed: () => onConfirmAction(action),
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFFD5D7D2),
                        foregroundColor: const Color(0xFF202120),
                      ),
                      child: const Text('Confirm'),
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
  const _SettingsDialog({required this.library});

  final LocalLibrary library;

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
      if (mounted) setState(() => _error = '$error');
    }
  }

  Future<void> _removeKey(int index) async {
    final updated = [..._keys]..removeAt(index);
    try {
      await widget.library.saveApiKeys(updated);
      if (mounted) setState(() => _keys = updated);
    } catch (error) {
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
                          icon: const Icon(Icons.remove_circle_outline),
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
