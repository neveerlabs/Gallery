import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:gallery/gallery_app.dart';
import 'package:gallery/models/media_asset.dart';
import 'package:gallery/services/chat_store.dart';
import 'package:gallery/services/local_library.dart';

class _EmptyLibrary extends LocalLibrary {
  _EmptyLibrary()
    : super(settingsPath: '/tmp/gallery-widget-test/settings.json');

  @override
  Future<String?> readRoot() async => null;

  @override
  Future<List<String>> readApiKeys() async => [];

  @override
  Future<List<String>> readFavoritePaths() async => [];

  @override
  Future<bool> hasLockedPin() async => false;
}

class _EmptyChatStore extends ChatStore {
  _EmptyChatStore() : super(databasePath: '/tmp/gallery-widget-test/chat.db');

  @override
  Future<List<ChatRecord>> loadMessages() async => [
    const ChatRecord(
      id: 'user-message',
      role: 'user',
      content: 'A brief user message',
      timestamp: 1,
      createdAtUtc: '2026-12-08T00:00:00.000Z',
      mediaPaths: ['/tmp/gallery-widget-test/attached-photo.jpg'],
    ),
  ];
}

class _SampleLibrary extends _EmptyLibrary {
  @override
  Stream<FileSystemEvent> watchRoot(String root) => const Stream.empty();

  @override
  Future<String?> readRoot() async => '/tmp';

  @override
  Future<List<MediaAsset>> scan(String root) async => [
    for (var index = 0; index < 3; index++)
      MediaAsset(
        path: '$root/photo-$index.jpg',
        name: 'photo-$index.jpg',
        kind: MediaKind.photo,
        size: 1024,
        modifiedAt: DateTime.utc(2026, 12, 8),
      ),
  ];

  @override
  Future<List<String>> listFolders(String root) async => ['Root folder'];
}

class _FailingInitLibrary extends _EmptyLibrary {
  @override
  Future<String?> readRoot() async => throw StateError('test initialization');
}

class _FoldersLibrary extends _SampleLibrary {
  final folders = <String>['Root folder', 'Empty'];

  @override
  Future<List<String>> listFolders(String root) async => List.of(folders);

  @override
  Future<String> createFolder(
    String root,
    String folderName, {
    String? parentPath,
  }) async {
    final validationError = LocalLibrary.validateFolderName(folderName);
    if (validationError != null) throw FormatException(validationError);
    if (folders.contains(folderName)) {
      throw FileSystemException('A folder with that name already exists.');
    }
    folders.add(folderName);
    return '$root/$folderName';
  }

  @override
  Future<String> renameFolder(
    String root,
    String folderPath,
    String requestedName,
  ) async {
    final oldLabel = folderPath.substring(root.length + 1);
    final validationError = LocalLibrary.validateFolderName(requestedName);
    if (validationError != null) throw FormatException(validationError);
    if (folders.contains(requestedName)) {
      throw FileSystemException('A folder with that name already exists.');
    }
    folders[folders.indexOf(oldLabel)] = requestedName;
    return '$root/$requestedName';
  }

  @override
  Future<void> deleteFolder(String root, String folderPath) async {
    folders.remove(folderPath.substring(root.length + 1));
  }
}

class _TrashLibrary extends _SampleLibrary {
  _TrashLibrary(List<TrashEntry> initialEntries)
    : entries = List.of(initialEntries);

  final List<TrashEntry> entries;
  final restored = <TrashEntry>[];
  final deleted = <TrashEntry>[];

  @override
  Future<List<TrashEntry>> listTrash(
    String root, {
    bool includeLocked = false,
  }) async => List.of(entries);

  @override
  Future<String> restoreTrashEntry(
    TrashEntry entry,
    String root, {
    bool allowLocked = false,
  }) async {
    restored.add(entry);
    entries.removeWhere((item) => item.path == entry.path);
    return entry.originalPath;
  }

  @override
  Future<void> deleteTrashEntry(TrashEntry entry, String root) async {
    deleted.add(entry);
    entries.removeWhere((item) => item.path == entry.path);
  }
}

class _FavoritesLibrary extends _SampleLibrary {
  final favoritePaths = <String>{};

  @override
  Future<List<String>> readFavoritePaths() async => favoritePaths.toList();

  @override
  Future<void> saveFavoritePaths(Iterable<String> paths) async {
    favoritePaths
      ..clear()
      ..addAll(paths);
  }
}

void main() {
  testWidgets('error notification clear action shows a delete icon', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      GalleryApp(
        library: _FailingInitLibrary(),
        chatStore: _EmptyChatStore(),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip('Error notifications'));
    await tester.pump();

    expect(find.text('Error notifications'), findsOneWidget);
    expect(find.byTooltip('Clear all'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byTooltip('Clear all'),
        matching: find.byIcon(Icons.delete_outline_rounded),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Gallery opens with a local media folder prompt', (tester) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      GalleryApp(library: _EmptyLibrary(), chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('Search library...'), findsOneWidget);
    expect(find.text('Your media, all in one place.'), findsOneWidget);
    expect(find.text('Choose media folder'), findsOneWidget);
    expect(
      Theme.of(tester.element(find.byType(GalleryHome))).brightness,
      Brightness.dark,
    );

    await tester.tap(find.text('Gemini'));
    await tester.pump();
    await tester.pump();
    expect(find.byTooltip('Close AI chat'), findsOneWidget);
    expect(find.text('Ask anything or create an image…'), findsOneWidget);
    expect(
      find.textContaining('Names are sent for semantic search'),
      findsNothing,
    );
    expect(tester.takeException(), isNull);

    final composer = find.byType(TextField).last;
    await tester.tap(composer);
    await tester.enterText(composer, 'First line');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(tester.widget<TextField>(composer).controller!.text, 'First line\n');

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump();
    expect(find.text('Gemini settings'), findsOneWidget);
  });

  testWidgets('left navigation collapses and expands without overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      GalleryApp(library: _EmptyLibrary(), chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    final sidebar = find.ancestor(
      of: find.byTooltip('Collapse sidebar'),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is AnimatedContainer &&
            widget.margin == const EdgeInsets.all(8),
      ),
    );
    expect(
      tester.widget<AnimatedContainer>(sidebar.first).constraints?.maxWidth,
      196,
    );

    await tester.tap(find.byTooltip('Collapse sidebar'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byTooltip('Expand sidebar'), findsOneWidget);
    final collapsedSidebar = find.ancestor(
      of: find.byTooltip('Expand sidebar'),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is AnimatedContainer &&
            widget.margin == const EdgeInsets.all(8),
      ),
    );
    expect(
      tester
          .widget<AnimatedContainer>(collapsedSidebar.first)
          .constraints
          ?.maxWidth,
      58,
    );
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip('Expand sidebar'));
    expect(tester.takeException(), isNull, reason: 'immediately after tap');
    for (var frame = 0; frame < 20; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.takeException(), isNull, reason: 'animation frame $frame');
    }
    expect(find.byTooltip('Collapse sidebar'), findsOneWidget);
    expect(
      tester.widget<AnimatedContainer>(sidebar.first).constraints?.maxWidth,
      196,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Folders Add creates a visible empty folder', (tester) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    final library = _FoldersLibrary();
    await tester.pumpWidget(
      GalleryApp(library: library, chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('Folders').first);
    await tester.pump();
    expect(find.text('Empty'), findsOneWidget);
    expect(find.text('0'), findsOneWidget);
    final emptyFolderTile = find
        .ancestor(of: find.text('Empty'), matching: find.byType(Material))
        .first;
    expect(
      find.descendant(
        of: emptyFolderTile,
        matching: find.byIcon(Icons.photo_outlined),
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Add').first);
    await tester.pump();
    final folderNameField = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(folderNameField, 'New Folder');
    await tester.tap(find.widgetWithText(FilledButton, 'Create'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('New Folder'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('folder grid supports selection, rename, and context delete', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      GalleryApp(library: _FoldersLibrary(), chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('Folders').first);
    await tester.pump();
    await tester.tap(find.text('Empty'));
    await tester.pump();
    expect(find.text('1 folder selected'), findsOneWidget);
    expect(find.text('Favorite'), findsNothing);
    expect(find.text('Send to Gemini Chat'), findsNothing);
    final selectedFolderCard = find
        .ancestor(of: find.text('Empty'), matching: find.byType(Material))
        .first;
    expect(
      find.descendant(
        of: selectedFolderCard,
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Rename').first);
    await tester.pump();
    final renameField = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(renameField, 'Renamed');
    await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Renamed'), findsOneWidget);

    await tester.tapAt(
      tester.getCenter(find.text('Renamed')),
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Delete'), findsWidgets);
    final folderDeleteMenuItem = find.byWidgetPredicate(
      (widget) => widget is PopupMenuItem<String> && widget.value == 'delete',
    );
    expect(folderDeleteMenuItem, findsOneWidget);
    await tester.tap(folderDeleteMenuItem);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.textContaining('permanently deleted'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Renamed'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('double-clicking a folder enters its media view', (tester) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      GalleryApp(library: _FoldersLibrary(), chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('Folders').first);
    await tester.pump();
    final folderPosition = tester.getCenter(find.text('Empty'));
    final firstTap = await tester.startGesture(folderPosition);
    await firstTap.up();
    await tester.pump(const Duration(milliseconds: 50));
    final secondTap = await tester.startGesture(folderPosition);
    await secondTap.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('No media in this folder yet.'), findsOneWidget);
    expect(find.text('1 folder selected'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('right-clicking a media tile shows its context actions', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      GalleryApp(library: _SampleLibrary(), chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    final tile = find
        .byWidgetPredicate(
          (widget) => widget.runtimeType.toString() == '_MediaTile',
        )
        .first;
    await tester.tapAt(tester.getCenter(tile), buttons: kSecondaryMouseButton);
    await tester.pump();

    expect(find.text('Favorite'), findsWidgets);
    expect(find.text('Move'), findsWidgets);
    expect(find.text('Send to Gemini Chat'), findsWidgets);
    expect(find.text('Rename'), findsOneWidget);
    expect(find.text('Move to Trash'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Trash selection offers only permanent delete and restore', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    final entries = [
      TrashEntry(
        path: '/tmp/gallery-trash/files/Album',
        infoPath: '/tmp/gallery-trash/info/Album.trashinfo',
        originalPath: '/tmp/gallery-library/Album',
        isDirectory: true,
        media: const [],
      ),
      TrashEntry(
        path: '/tmp/gallery-trash/files/Old',
        infoPath: '/tmp/gallery-trash/info/Old.trashinfo',
        originalPath: '/tmp/gallery-library/Old',
        isDirectory: true,
        media: const [],
      ),
    ];
    final library = _TrashLibrary(entries);
    await tester.pumpWidget(
      GalleryApp(library: library, chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('Trash').first);
    await tester.pump();
    await tester.pump();
    expect(find.text('Album'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byTooltip('Refresh Trash'),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is CustomPaint &&
              widget.painter.runtimeType.toString() == '_RefreshArrowPainter',
        ),
      ),
      findsOneWidget,
    );

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.text('2 selected'), findsOneWidget);
    await tester.tap(find.text('Select all / Clear'));
    await tester.pump();
    expect(find.text('2 selected'), findsNothing);

    await tester.tap(find.text('Album'));
    await tester.pump();
    expect(find.text('1 selected'), findsOneWidget);
    expect(find.text('Select all / Clear'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    expect(find.text('Restore'), findsOneWidget);
    expect(
      find.descendant(
        of: find.widgetWithText(TextButton, 'Delete'),
        matching: find.byIcon(Icons.delete_outline_rounded),
      ),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.restore_rounded), findsOneWidget);
    expect(find.text('Favorite'), findsNothing);
    expect(find.text('Move'), findsNothing);
    expect(find.text('Send to Gemini Chat'), findsNothing);

    await tester.tap(find.text('Restore'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(library.restored, hasLength(1));
    expect(find.text('Restored to original location'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));

    await tester.tap(find.text('Old'));
    await tester.pump();
    await tester.tap(find.text('Delete'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.textContaining('permanently deleted'), findsOneWidget);
    await tester.tap(find.text('Delete permanently'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(library.deleted, hasLength(1));
    expect(find.text('Permanently deleted'), findsOneWidget);
    expect(find.text('Old'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('Trash is empty'), findsOneWidget);
    expect(
      find.descendant(
        of: find.widgetWithText(TextButton, 'Refresh'),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is CustomPaint &&
              widget.painter.runtimeType.toString() == '_RefreshArrowPainter',
        ),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected media opens folder and Locked Folder destinations', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      GalleryApp(library: _FoldersLibrary(), chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    final firstTile = find
        .byWidgetPredicate(
          (widget) => widget.runtimeType.toString() == '_MediaTile',
        )
        .first;
    final hoverGesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    await hoverGesture.moveTo(tester.getCenter(firstTile));
    await tester.pump();
    await tester.tap(find.byTooltip('Select item').first);
    await tester.pump();
    await tester.tap(find.text('Move').first);
    await tester.pump();

    expect(find.text('Move media'), findsOneWidget);
    expect(find.text('Root folder'), findsOneWidget);
    expect(find.text('Empty'), findsOneWidget);
    expect(find.text('Locked Folder'), findsOneWidget);
    expect(
      find.textContaining('excluded from AI analysis, search, and chat'),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel').last);
    await tester.pump();
    await hoverGesture.removePointer();
    expect(tester.takeException(), isNull);
  });

  testWidgets('chat message attachments render above compact user bubbles', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      GalleryApp(library: _SampleLibrary(), chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('Gemini'));
    await tester.pump();
    await tester.pump();

    final attachedMedia = find.text('attached-photo.jpg');
    final userText = find.text('A brief user message');
    expect(attachedMedia, findsOneWidget);
    expect(userText, findsOneWidget);
    expect(
      tester.getTopLeft(attachedMedia).dy,
      lessThan(tester.getTopLeft(userText).dy),
    );

    final userBubble = find.ancestor(
      of: userText,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is Container &&
            widget.decoration is BoxDecoration &&
            (widget.decoration! as BoxDecoration).color ==
                const Color(0xFF393B39),
      ),
    );
    expect(userBubble, findsOneWidget);
    expect(tester.getSize(userBubble).width, lessThan(320));

    await tester.tap(find.byTooltip('Attach photos or videos'));
    await tester.pump();
    await tester.pump();
    final pickerGrid = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(GridView),
    );
    expect(pickerGrid, findsOneWidget);
    expect(find.text('photo-0.jpg'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('media preview auto-hides controls and resets zoom on release', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      GalleryApp(library: _SampleLibrary(), chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();
    final mediaTile = find
        .byWidgetPredicate(
          (widget) => widget.runtimeType.toString() == '_MediaTile',
        )
        .first;
    await tester.tap(mediaTile);
    await tester.pump();

    expect(find.byTooltip('Media actions'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is CustomPaint &&
            widget.painter.runtimeType.toString() == '_MoreActionsIconPainter',
      ),
      findsOneWidget,
    );
    expect(find.text('Ask AI about this item'), findsOneWidget);

    final stage = tester.getRect(find.byType(Dialog).last);
    final center = stage.center;
    final headerOpacity = find.ancestor(
      of: find.byTooltip('Media actions'),
      matching: find.byType(AnimatedOpacity),
    );
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.moveTo(center);
    await tester.pump();
    expect(tester.widget<AnimatedOpacity>(headerOpacity.first).opacity, 1);
    await tester.tap(find.byTooltip('Media actions'));
    await tester.pump(const Duration(milliseconds: 300));
    final renameMenuItem = tester.widget<Text>(find.text('Rename'));
    expect(renameMenuItem.style?.color, Colors.white);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.moveTo(Offset(stage.left + 20, center.dy));
    await tester.pump(const Duration(milliseconds: 1500));
    expect(tester.widget<AnimatedOpacity>(headerOpacity.first).opacity, 0);

    await gesture.moveTo(center);
    await gesture.down(center);
    await gesture.up();
    await gesture.down(center);
    await gesture.up();
    await gesture.down(center);
    await gesture.moveTo(center.translate(60, -60));
    await tester.pump();

    var mediaTransform = tester.widget<Transform>(find.byType(Transform).last);
    expect(mediaTransform.transform.getMaxScaleOnAxis(), greaterThan(1.5));
    await gesture.up();
    await tester.pump();
    mediaTransform = tester.widget<Transform>(find.byType(Transform).last);
    expect(mediaTransform.transform.getMaxScaleOnAxis(), 1);
    expect(tester.takeException(), isNull);
    await gesture.removePointer();
  });

  testWidgets('persists grid, bulk, and preview favorite changes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(2400, 1080);
    tester.view.devicePixelRatio = 1;
    final library = _FavoritesLibrary();
    await tester.pumpWidget(
      GalleryApp(library: library, chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    final tiles = find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == '_MediaTile',
    );
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await pointer.addPointer();
    await pointer.moveTo(tester.getCenter(tiles.at(0)));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(
      find.descendant(
        of: tiles.at(0),
        matching: find.byTooltip('Add favorite'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(library.favoritePaths, contains('/tmp/photo-0.jpg'));

    await pointer.moveTo(tester.getCenter(tiles.at(1)));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(
      find.descendant(of: tiles.at(1), matching: find.byTooltip('Select item')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('1 selected'), findsOneWidget);
    await tester.tap(find.text('Favorite'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      library.favoritePaths,
      containsAll(['/tmp/photo-0.jpg', '/tmp/photo-1.jpg']),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(library.favoritePaths, contains('/tmp/photo-0.jpg'));
    expect(library.favoritePaths, isNot(contains('/tmp/photo-1.jpg')));

    await tester.tap(find.byTooltip('Clear selection'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(tiles.at(2));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    final stage = tester.getRect(find.byType(Dialog).last);
    await pointer.moveTo(stage.center);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byTooltip('Media actions'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('Add favorite'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(library.favoritePaths, contains('/tmp/photo-2.jpg'));
    expect(find.text('Undo'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(library.favoritePaths, isNot(contains('/tmp/photo-2.jpg')));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 200));
    await pointer.removePointer();
    expect(tester.takeException(), isNull);
  });
}
