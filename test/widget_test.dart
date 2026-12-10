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
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 200));
    await pointer.removePointer();
    expect(tester.takeException(), isNull);
  });
}
