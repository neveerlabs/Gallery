import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:gallery/models/media_asset.dart';
import 'package:gallery/services/chat_store.dart';
import 'package:gallery/services/gemini_service.dart';
import 'package:gallery/services/local_library.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  test(
    'persists chat messages and original attachment paths in SQLite',
    () async {
      final directory = await Directory.systemTemp.createTemp('gallery-chat-');
      addTearDown(() => directory.delete(recursive: true));
      final databasePath = '${directory.path}/data/chat.sqlite3';
      const originalPath = '/home/test/Pictures/original photo.jpg';
      final store = ChatStore(databasePath: databasePath);

      final saved = await store.addMessage(
        role: 'user',
        content: 'Describe this photo',
        mediaPaths: const [originalPath],
      );
      final generated = MediaAsset(
        path: '${directory.path}/Generated/result.png',
        name: 'result.png',
        kind: MediaKind.generated,
        size: 32,
        modifiedAt: DateTime.utc(2026, 12, 8),
      );
      await store.addMessage(
        role: 'model',
        content: 'Generated image saved.',
        generated: generated,
      );
      await store.close();

      final reopened = ChatStore(databasePath: databasePath);
      final messages = await reopened.loadMessages();

      expect(messages, hasLength(2));
      expect(messages.first.id, saved.id);
      expect(messages.first.role, 'user');
      expect(messages.first.content, 'Describe this photo');
      expect(messages.first.mediaPaths, [originalPath]);
      expect(messages.first.createdAtUtc, endsWith('Z'));
      expect(messages.last.role, 'model');
      expect(messages.last.generated?.path, generated.path);
      expect(File(originalPath).existsSync(), isFalse);
      await reopened.close();

      sqfliteFfiInit();
      final database = await databaseFactoryFfi.openDatabase(databasePath);
      final columns = await database.rawQuery('PRAGMA table_info(messages)');
      expect(
        columns.map((column) => column['name']),
        containsAll([
          'id',
          'role',
          'content',
          'timestamp',
          'created_at_utc',
          'media',
        ]),
      );
      await database.close();
    },
  );

  test('upgrades the existing chat database with an embedding index', () async {
    final directory = await Directory.systemTemp.createTemp(
      'gallery-chat-migration-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final databasePath = '${directory.path}/chat.sqlite3';
    sqfliteFfiInit();
    final oldDatabase = await databaseFactoryFfi.openDatabase(
      databasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, version) async {
          await db.execute('''
            CREATE TABLE messages (
              id TEXT PRIMARY KEY,
              role TEXT NOT NULL CHECK (role IN ('user', 'model')),
              content TEXT NOT NULL,
              timestamp INTEGER NOT NULL,
              created_at_utc TEXT NOT NULL,
              media TEXT
            )
          ''');
          await db.insert('messages', {
            'id': 'existing',
            'role': 'user',
            'content': 'Old saved message',
            'timestamp': 1,
            'created_at_utc': '2026-12-08T00:00:00.000Z',
          });
        },
      ),
    );
    await oldDatabase.close();

    final store = ChatStore(databasePath: databasePath);
    expect((await store.loadMessages()).single.content, 'Old saved message');
    expect(await store.loadMessageEmbeddings(), isEmpty);
    await store.close();
  });

  group('Local media naming', () {
    test('keeps the existing extension and appends it when omitted', () {
      expect(normalizedMediaName('PHOTO.JPG', 'Sunset'), 'Sunset.jpg');
      expect(normalizedMediaName('clip.mp4', 'Vacation.MP4'), 'Vacation.MP4');
    });

    test('rejects path traversal and changing media type', () {
      expect(
        () => normalizedMediaName('photo.jpg', '../outside'),
        throwsFormatException,
      );
      expect(
        () => normalizedMediaName('photo.jpg', 'other.png'),
        throwsFormatException,
      );
    });
  });

  group('Gemini requests', () {
    test('classifies errors that should rotate to another API key', () {
      expect(GeminiService.shouldTryNextKey(401), isTrue);
      expect(GeminiService.shouldTryNextKey(429), isTrue);
      expect(GeminiService.shouldTryNextKey(503), isTrue);
      expect(GeminiService.shouldTryNextKey(400), isFalse);
    });

    test('maps common attachment extensions to MIME types', () {
      expect(GeminiService.mimeTypeForPath('/tmp/image.JPG'), 'image/jpeg');
      expect(GeminiService.mimeTypeForPath('/tmp/clip.webm'), 'video/webm');
      expect(MediaAsset.kindForPath('/tmp/image.PNG'), MediaKind.photo);
      expect(MediaAsset.kindForPath('/tmp/clip.MP4'), MediaKind.video);
      expect(MediaAsset.kindForPath('/tmp/readme.txt'), isNull);
    });

    test(
      'retrieves relevant chat turns and reuses their local embeddings',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'gallery-chat-rag-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final library = LocalLibrary(
          settingsPath: '${directory.path}/settings.json',
        );
        await library.saveApiKeys(['test-key']);
        final store = ChatStore(databasePath: '${directory.path}/chat.sqlite3');
        final messages = <ChatRecord>[
          await store.addMessage(
            role: 'user',
            content: 'Plan a quiet mountain hiking trip',
          ),
          await store.addMessage(
            role: 'model',
            content: 'A two-day mountain itinerary with an easy trail.',
          ),
        ];
        for (var index = 0; index < 12; index++) {
          messages.add(
            await store.addMessage(
              role: index.isEven ? 'user' : 'model',
              content: 'Unrelated conversation detail $index',
            ),
          );
        }
        final requestPaths = <String>[];
        final requestBodies = <String>[];
        final client = MockClient((request) async {
          requestPaths.add(request.url.path);
          requestBodies.add(request.body);
          if (request.url.path.endsWith(':generateContent')) {
            return http.Response(
              jsonEncode({
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': 'A relevant reply.'},
                      ],
                    },
                  },
                ],
              }),
              200,
            );
          }
          if (request.url.path.endsWith(':batchEmbedContents')) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final batch = body['requests'] as List;
            return http.Response(
              jsonEncode({
                'embeddings': [
                  for (final item in batch)
                    {
                      'values':
                          ((item
                                      as Map<
                                        String,
                                        dynamic
                                      >)['content']['parts'][0]['text']
                                  as String)
                              .toLowerCase()
                              .contains('mountain')
                          ? [1.0, 0.0]
                          : [0.0, 1.0],
                    },
                ],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'embedding': {
                'values': [1.0, 0.0],
              },
            }),
            200,
          );
        });
        final service = GeminiService(
          library,
          chatStore: store,
          client: client,
        );

        final firstResult = await service.retrieveRelevantChatHistory(
          'Suggest mountain hikes',
          messages,
        );
        final secondResult = await service.retrieveRelevantChatHistory(
          'Suggest mountain hikes',
          messages,
        );

        expect(firstResult, hasLength(2));
        expect(firstResult.map((turn) => turn.text), [
          messages[0].content,
          messages[1].content,
        ]);
        expect(secondResult.map((turn) => turn.text), [
          messages[0].content,
          messages[1].content,
        ]);
        await service.chat(
          prompt: 'Suggest mountain hikes',
          history: firstResult,
          attachmentPaths: const [],
          root: null,
        );
        final chatRequest =
            jsonDecode(requestBodies.last) as Map<String, dynamic>;
        final sentHistory = jsonEncode(chatRequest['contents']);
        expect(sentHistory, contains(messages[0].content));
        expect(sentHistory, contains(messages[1].content));
        expect(sentHistory, isNot(contains('Unrelated conversation detail')));
        expect(
          requestPaths.where((path) => path.endsWith(':batchEmbedContents')),
          hasLength(1),
        );
        await store.close();
      },
    );

    test(
      'retries a rate-limited key and returns the next key response',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'gallery-keys-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final library = LocalLibrary(
          settingsPath: '${directory.path}/settings.json',
        );
        await library.saveApiKeys(['first-key', 'second-key']);
        final usedKeys = <String>[];
        final client = MockClient((request) async {
          final key = request.headers['x-goog-api-key']!;
          usedKeys.add(key);
          if (key == 'first-key') {
            return http.Response(
              jsonEncode({
                'error': {'message': 'rate limited'},
              }),
              429,
            );
          }
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': 'Ready.'},
                    ],
                  },
                },
              ],
            }),
            200,
          );
        });

        final reply = await GeminiService(library, client: client).chat(
          prompt: 'Hello',
          history: const [],
          attachmentPaths: const [],
          root: null,
        );

        expect(reply.text, 'Ready.');
        expect(usedKeys, ['first-key', 'second-key']);
      },
    );

    test(
      'retrieves semantic media matches and caches local embeddings',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'gallery-semantic-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final library = LocalLibrary(
          settingsPath: '${directory.path}/settings.json',
        );
        await library.saveApiKeys(['test-key']);
        final requests = <String>[];
        final client = MockClient((request) async {
          requests.add(request.url.path);
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          if (request.url.path.endsWith(':batchEmbedContents')) {
            final batch = body['requests'] as List;
            return http.Response(
              jsonEncode({
                'embeddings': [
                  for (final item in batch)
                    {
                      'values':
                          (item
                                  as Map<
                                    String,
                                    dynamic
                                  >)['content']['parts'][0]['text']
                              .toString()
                              .toLowerCase()
                              .contains('beach')
                          ? [1.0, 0.0]
                          : [0.0, 1.0],
                    },
                ],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'embedding': {
                'values': [1.0, 0.0],
              },
            }),
            200,
          );
        });

        final beach = MediaAsset(
          path: '${directory.path}/Beach/summer.jpg',
          name: 'summer.jpg',
          kind: MediaKind.photo,
          size: 12,
          modifiedAt: DateTime.utc(2025),
        );
        final cat = MediaAsset(
          path: '${directory.path}/Pets/cat.jpg',
          name: 'cat.jpg',
          kind: MediaKind.photo,
          size: 24,
          modifiedAt: DateTime.utc(2025),
        );
        final service = GeminiService(library, client: client);

        final matches = await service.retrieveRelevantAssets('ocean beach', [
          beach,
          cat,
        ]);

        expect(matches, [beach]);
        expect(requests, hasLength(2));
        expect(await library.readSemanticIndex(), contains(beach.path));
      },
    );
  });

  test('scans nested media and marks generated images', () async {
    final directory = await Directory.systemTemp.createTemp('gallery-scan-');
    addTearDown(() => directory.delete(recursive: true));
    final generated = Directory('${directory.path}/Generated')..createSync();
    final photo = File('${directory.path}/photo.jpg')..writeAsBytesSync([1]);
    final output = File('${generated.path}/result.png')..writeAsBytesSync([1]);
    File('${directory.path}/notes.txt').writeAsBytesSync([1]);

    final assets = await LocalLibrary(
      settingsPath: '${directory.path}/settings.json',
    ).scan(directory.path);

    expect(
      assets.map((asset) => asset.name),
      containsAll(['photo.jpg', 'result.png']),
    );
    expect(
      assets.singleWhere((asset) => asset.path == photo.path).kind,
      MediaKind.photo,
    );
    expect(
      assets.singleWhere((asset) => asset.path == output.path).kind,
      MediaKind.generated,
    );
  });
}
