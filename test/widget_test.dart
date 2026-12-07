import 'package:flutter/material.dart';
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

void main() {
  testWidgets('Gallery opens with a local media folder prompt', (tester) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      GalleryApp(library: _EmptyLibrary(), chatStore: _EmptyChatStore()),
    );
    await tester.pump();
    await tester.pump();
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
}
