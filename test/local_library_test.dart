import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:gallery/models/media_analysis.dart';
import 'package:gallery/models/media_asset.dart';
import 'package:gallery/services/chat_store.dart';
import 'package:gallery/services/gemini_service.dart';
import 'package:gallery/services/local_library.dart';
import 'package:path/path.dart' as p;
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
      final usageTable = await database.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'media_reference_usage'",
      );
      expect(usageTable, hasLength(1));
      final analysisColumns = await database.rawQuery(
        'PRAGMA table_info(media_analyses)',
      );
      expect(
        analysisColumns.map((column) => column['name']),
        containsAll(['path', 'original_name', 'signature', 'description']),
      );
      expect(
        analysisColumns.map((column) => column['name']),
        containsAll([
          'visual_prompt',
          'composition',
          'lighting',
          'color_palette',
          'camera_perspective',
          'texture_details',
          'scene_tags_json',
          'pose_tags_json',
          'clothing_tags_json',
          'expression_tags_json',
          'subject_tags_json',
          'photorealism_score',
          'visual_quality_score',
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

  test(
    'upgrades the existing media-analysis table with prompt details',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-chat-v4-migration-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final databasePath = '${directory.path}/chat.sqlite3';
      sqfliteFfiInit();
      final oldDatabase = await databaseFactoryFfi.openDatabase(
        databasePath,
        options: OpenDatabaseOptions(
          version: 4,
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
            await db.execute('''
            CREATE TABLE message_embeddings (
              message_id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
              content_hash TEXT NOT NULL,
              vector_json TEXT NOT NULL
            )
          ''');
            await db.execute('''
            CREATE TABLE media_analyses (
              path TEXT PRIMARY KEY,
              original_name TEXT,
              signature TEXT NOT NULL,
              description TEXT,
              suggested_name TEXT,
              tags_json TEXT NOT NULL,
              confidence REAL,
              error TEXT,
              analyzed_at TEXT NOT NULL
            )
          ''');
          },
        ),
      );
      await oldDatabase.close();

      final store = ChatStore(databasePath: databasePath);
      expect(await store.loadMediaAnalyses(), isEmpty);
      await store.close();
      final migrated = await databaseFactoryFfi.openDatabase(databasePath);
      final columns = await migrated.rawQuery(
        'PRAGMA table_info(media_analyses)',
      );
      expect(
        columns.map((column) => column['name']),
        containsAll([
          'visual_prompt',
          'photorealism_score',
          'visual_quality_score',
          'scene_tags_json',
          'pose_tags_json',
          'clothing_tags_json',
          'expression_tags_json',
          'subject_tags_json',
        ]),
      );
      await migrated.close();
    },
  );

  test(
    'persists media analysis and updates chat attachment paths on rename',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-media-analysis-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = ChatStore(databasePath: '${directory.path}/chat.sqlite3');
      const oldPath = '/media/old-name.jpg';
      const newPath = '/media/sunset-over-water.jpg';
      await store.addMessage(
        role: 'user',
        content: 'What is in this picture?',
        mediaPaths: const [oldPath],
      );
      await store.saveMediaAnalysis(
        const MediaAnalysis(
          path: oldPath,
          originalName: 'old-name.jpg',
          signature: '123:456',
          description: 'Sunset over a calm sea.',
          suggestedName: 'sunset-over-water',
          tags: ['sunset', 'sea'],
          sceneTags: ['bedroom'],
          poseTags: ['sitting on bed'],
          clothingTags: ['crop top'],
          expressionTags: ['smiling'],
          subjectTags: ['person', 'long dark hair'],
          confidence: 0.94,
          error: null,
          analyzedAt: '2026-12-08T00:00:00.000Z',
        ),
      );

      await store.recordMediaReferencesUsed([oldPath]);
      await store.recordMediaReferencesUsed([oldPath]);
      await store.replaceMediaPath(oldPath, newPath);

      expect((await store.loadMessages()).single.mediaPaths, [newPath]);
      expect(await store.loadMediaReferenceUsage(), {newPath: 2});
      expect(await store.loadMediaAnalyses(), isEmpty);
      await store.saveMediaAnalysis(
        const MediaAnalysis(
          path: newPath,
          originalName: 'old-name.jpg',
          signature: '123:456',
          description: 'Sunset over a calm sea.',
          suggestedName: 'sunset-over-water',
          tags: ['sunset', 'sea'],
          sceneTags: ['bedroom'],
          poseTags: ['sitting on bed'],
          clothingTags: ['crop top'],
          expressionTags: ['smiling'],
          subjectTags: ['person', 'long dark hair'],
          confidence: 0.94,
          error: null,
          analyzedAt: '2026-12-08T00:00:00.000Z',
        ),
      );
      expect((await store.loadMediaAnalyses())[newPath]?.tags, [
        'sunset',
        'sea',
      ]);
      final analysis = (await store.loadMediaAnalyses())[newPath]!;
      expect(analysis.sceneTags, ['bedroom']);
      expect(
        mediaTagRelevance(
          analysis,
          'portrait of a smiling person wearing a crop top in a bedroom',
        ),
        greaterThan(0.25),
      );
      await store.close();
    },
  );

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

    test(
      'AI filenames are sanitized and collisions get a unique suffix',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'gallery-ai-rename-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final source = File('${directory.path}/IMG_4827.JPG')
          ..writeAsBytesSync([1, 2, 3]);
        File('${directory.path}/sunset-over-lake.jpg').writeAsBytesSync([4]);
        final asset = await MediaAsset.fromFile(source, root: directory.path);

        final renamed = await LocalLibrary(
          settingsPath: '${directory.path}/settings.json',
        ).renameFromAi(asset, 'Sunset over Lake!', directory.path);

        expect(renamed.name, 'sunset-over-lake (1).jpg');
        expect(await File(renamed.path).readAsBytes(), [1, 2, 3]);
        expect(await source.exists(), isFalse);
      },
    );
  });

  group('Local library folders', () {
    test(
      'creates visible folders and rejects invalid or duplicate names',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'gallery-folders-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final library = LocalLibrary(
          settingsPath: '${directory.path}/settings.json',
        );

        expect(
          await library.createFolder(directory.path, '  Trips  '),
          p.join(directory.path, 'Trips'),
        );
        for (final name in [
          '',
          '   ',
          '.',
          '..',
          '.hidden',
          'two/parts',
          r'two\parts',
          'line\nbreak',
        ]) {
          await expectLater(
            library.createFolder(directory.path, name),
            throwsFormatException,
            reason: 'Rejected folder name: $name',
          );
        }
        await expectLater(
          library.createFolder(directory.path, 'Trips'),
          throwsA(isA<FileSystemException>()),
        );

        final lockedDirectory = Directory(p.join(directory.path, '.locked'))
          ..createSync();
        await Directory(p.join(directory.path, '.hidden')).create();
        await Directory(p.join(directory.path, 'Trips', 'Nested')).create();
        await expectLater(
          library.createFolder(
            directory.path,
            'Private child',
            parentPath: lockedDirectory.path,
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await library.listFolders(directory.path), [
          'Root folder',
          'Trips',
          'Trips/Nested',
        ]);
      },
    );

    test('renames folders and recursively deletes nested contents', () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-folder-management-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final oldFolder = Directory(p.join(directory.path, 'Old'))..createSync();
      final nested = Directory(p.join(oldFolder.path, 'Nested'))..createSync();
      final media = File(p.join(nested.path, 'photo.jpg'))
        ..writeAsBytesSync([1, 2, 3]);
      final library = LocalLibrary(
        settingsPath: '${directory.path}/settings.json',
      );

      final renamedPath = await library.renameFolder(
        directory.path,
        oldFolder.path,
        'New',
      );
      expect(renamedPath, p.join(directory.path, 'New'));
      expect(
        await File(p.join(renamedPath, 'Nested', 'photo.jpg')).exists(),
        isTrue,
      );
      await expectLater(
        library.renameFolder(directory.path, renamedPath, '..'),
        throwsFormatException,
      );
      Directory(p.join(directory.path, 'Sibling')).createSync();
      await expectLater(
        library.renameFolder(directory.path, renamedPath, 'Sibling'),
        throwsA(isA<FileSystemException>()),
      );

      await library.deleteFolder(directory.path, renamedPath);
      expect(await Directory(renamedPath).exists(), isFalse);
      expect(await media.exists(), isFalse);
      await expectLater(
        library.deleteFolder(directory.path, directory.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(await nested.exists(), isFalse);
    });

    test('moves media without overwriting destination filenames', () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-move-folder-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final targetDirectory = Directory(p.join(directory.path, 'Trips'))
        ..createSync();
      final sourceFile = File(p.join(directory.path, 'photo.jpg'))
        ..writeAsBytesSync([1, 2, 3]);
      File(p.join(targetDirectory.path, 'photo.jpg')).writeAsBytesSync([4]);
      final asset = await MediaAsset.fromFile(sourceFile, root: directory.path);
      final library = LocalLibrary(
        settingsPath: '${directory.path}/settings.json',
      );

      final moved = await library.moveToFolder(
        asset,
        directory.path,
        targetDirectory.path,
      );

      expect(moved.name, 'photo (1).jpg');
      expect(await File(moved.path).readAsBytes(), [1, 2, 3]);
      expect(
        await File(p.join(targetDirectory.path, 'photo.jpg')).readAsBytes(),
        [4],
      );
      expect(await sourceFile.exists(), isFalse);
    });

    test('refuses to move main-library media into Locked Folder', () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-move-private-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final sourceFile = File(p.join(directory.path, 'photo.jpg'))
        ..writeAsBytesSync([1]);
      final lockedDirectory = Directory(p.join(directory.path, '.locked'))
        ..createSync();
      final asset = await MediaAsset.fromFile(sourceFile, root: directory.path);
      final library = LocalLibrary(
        settingsPath: '${directory.path}/settings.json',
      );

      await expectLater(
        library.moveToFolder(asset, directory.path, lockedDirectory.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(await sourceFile.exists(), isTrue);
    });
  });

  group('Local Trash', () {
    test('lists only supported media and managed folders', () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-trash-list-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final trashRoot = Directory(p.join(directory.path, 'Trash'));
      final files = Directory(p.join(trashRoot.path, 'files'))
        ..createSync(recursive: true);
      final info = Directory(p.join(trashRoot.path, 'info'))..createSync();
      final root = p.join(directory.path, 'Library');
      Directory(root).createSync();

      final folder = Directory(p.join(files.path, 'Vacation'))..createSync();
      File(p.join(folder.path, 'photo.jpg')).writeAsBytesSync([1]);
      File(p.join(folder.path, 'notes.txt')).writeAsStringSync('not media');
      Directory(p.join(folder.path, '.locked')).createSync();
      File(p.join(folder.path, '.locked', 'private.jpg')).writeAsBytesSync([2]);
      final generated = Directory(p.join(files.path, 'Generated'))
        ..createSync();
      File(p.join(generated.path, 'output.png')).writeAsBytesSync([3]);
      File(p.join(files.path, 'single.mp4')).writeAsBytesSync([5]);
      File(p.join(files.path, 'unrelated.txt')).writeAsStringSync('ignore');
      File(p.join(files.path, 'external.jpg')).writeAsBytesSync([4]);

      Future<void> writeTrashInfo(String name, String originalPath) async {
        final encodedPath = Uri.encodeComponent(originalPath)
            .replaceAll('%2F', '/');
        await File(p.join(info.path, '$name.trashinfo')).writeAsString(
          '[Trash Info]\nPath=$encodedPath\nDeletionDate=2026-12-11T00:00:00\n',
        );
      }

      await writeTrashInfo('Vacation', p.join(root, 'Vacation'));
      await writeTrashInfo('Generated', p.join(root, 'Generated'));
      await writeTrashInfo('single.mp4', p.join(root, 'single.mp4'));
      await writeTrashInfo('unrelated.txt', p.join(root, 'unrelated.txt'));
      await writeTrashInfo(
        'external.jpg',
        p.join(directory.path, 'external.jpg'),
      );

      final library = LocalLibrary(
        settingsPath: p.join(directory.path, 'settings.json'),
        trashRoot: trashRoot.path,
      );
      final entries = await library.listTrash(root);

      expect(entries.map((entry) => entry.name), [
        'Generated',
        'single.mp4',
        'Vacation',
      ]);
      final generatedEntry = entries.first;
      expect(generatedEntry.media, hasLength(1));
      expect(generatedEntry.media.single.asset.kind, MediaKind.generated);
      final singleFileEntry = entries[1];
      expect(singleFileEntry.isDirectory, isFalse);
      expect(singleFileEntry.media.single.asset.kind, MediaKind.video);
      final vacationEntry = entries.last;
      expect(vacationEntry.isDirectory, isTrue);
      expect(vacationEntry.media.map((item) => item.asset.name), ['photo.jpg']);
      expect(vacationEntry.originalMediaPaths, [
        p.join(root, 'Vacation', 'photo.jpg'),
      ]);
    });

    test('restores folders to a collision-safe original location', () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-trash-restore-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final trashRoot = Directory(p.join(directory.path, 'Trash'));
      final files = Directory(p.join(trashRoot.path, 'files'))
        ..createSync(recursive: true);
      final info = Directory(p.join(trashRoot.path, 'info'))..createSync();
      final root = Directory(p.join(directory.path, 'Library'))..createSync();
      final originalFolder = Directory(p.join(root.path, 'Album'))
        ..createSync();
      File(p.join(originalFolder.path, 'existing.jpg')).writeAsBytesSync([9]);
      final trashedFolder = Directory(p.join(files.path, 'Album'))
        ..createSync();
      File(p.join(trashedFolder.path, 'photo.jpg')).writeAsBytesSync([1, 2]);
      final originalPath = p.join(root.path, 'Album');
      final encodedPath = Uri.encodeComponent(originalPath)
          .replaceAll('%2F', '/');
      final infoFile = File(p.join(info.path, 'Album.trashinfo'))
        ..writeAsStringSync(
          '[Trash Info]\nPath=$encodedPath\nDeletionDate=2026-12-11T00:00:00\n',
        );
      final library = LocalLibrary(
        settingsPath: p.join(directory.path, 'settings.json'),
        trashRoot: trashRoot.path,
      );
      final entry = (await library.listTrash(root.path)).single;

      await library.restoreTrashEntry(entry, root.path);

      final restoredFolder = Directory(p.join(root.path, 'Album (1)'));
      expect(
        await File(p.join(restoredFolder.path, 'photo.jpg')).readAsBytes(),
        [1, 2],
      );
      expect(
        await File(p.join(originalFolder.path, 'existing.jpg')).exists(),
        isTrue,
      );
      expect(await trashedFolder.exists(), isFalse);
      expect(await infoFile.exists(), isFalse);
    });

    test('restores locked media only through the explicit locked flow', () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-trash-locked-restore-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final trashRoot = Directory(p.join(directory.path, 'Trash'));
      final files = Directory(p.join(trashRoot.path, 'files'))
        ..createSync(recursive: true);
      final info = Directory(p.join(trashRoot.path, 'info'))..createSync();
      final root = Directory(p.join(directory.path, 'Library'))..createSync();
      final trashedMedia = File(p.join(files.path, 'secret.jpg'))
        ..writeAsBytesSync([1, 2, 3]);
      final originalPath = p.join(root.path, '.locked', 'secret.jpg');
      final encodedPath = Uri.encodeComponent(originalPath)
          .replaceAll('%2F', '/');
      final infoFile = File(p.join(info.path, 'secret.jpg.trashinfo'))
        ..writeAsStringSync(
          '[Trash Info]\nPath=$encodedPath\nDeletionDate=2026-12-11T00:00:00\n',
        );
      final library = LocalLibrary(
        settingsPath: p.join(directory.path, 'settings.json'),
        trashRoot: trashRoot.path,
      );

      expect(await library.listTrash(root.path), isEmpty);
      final entries = await library.listTrash(root.path, includeLocked: true);
      expect(entries, hasLength(1));
      final restoredPath = await library.restoreTrashEntry(
        entries.single,
        root.path,
        allowLocked: true,
      );

      expect(restoredPath, originalPath);
      expect(await File(originalPath).readAsBytes(), [1, 2, 3]);
      expect(await trashedMedia.exists(), isFalse);
      expect(await infoFile.exists(), isFalse);
      expect(await library.listTrash(root.path), isEmpty);
    });

    test('undo folder creation only deletes an empty managed folder', () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-empty-folder-undo-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final root = Directory(p.join(directory.path, 'Library'))..createSync();
      final empty = Directory(p.join(root.path, 'Empty'))..createSync();
      final nonEmpty = Directory(p.join(root.path, 'Non-empty'))..createSync();
      File(p.join(nonEmpty.path, 'photo.jpg')).writeAsBytesSync([1]);
      final library = LocalLibrary(
        settingsPath: p.join(directory.path, 'settings.json'),
      );

      await library.deleteEmptyFolder(root.path, empty.path);

      expect(await empty.exists(), isFalse);
      await expectLater(
        library.deleteEmptyFolder(root.path, nonEmpty.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(await nonEmpty.exists(), isTrue);
    });

    test('permanently deletes a trashed folder and its metadata', () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-trash-delete-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final trashRoot = Directory(p.join(directory.path, 'Trash'));
      final files = Directory(p.join(trashRoot.path, 'files'))
        ..createSync(recursive: true);
      final info = Directory(p.join(trashRoot.path, 'info'))..createSync();
      final root = Directory(p.join(directory.path, 'Library'))..createSync();
      final trashedFolder = Directory(p.join(files.path, 'Album'))
        ..createSync();
      Directory(p.join(trashedFolder.path, 'Nested')).createSync();
      File(p.join(trashedFolder.path, 'Nested', 'photo.jpg'))
          .writeAsBytesSync([1]);
      final originalPath = p.join(root.path, 'Album');
      final encodedPath = Uri.encodeComponent(originalPath)
          .replaceAll('%2F', '/');
      final infoFile = File(p.join(info.path, 'Album.trashinfo'))
        ..writeAsStringSync(
          '[Trash Info]\nPath=$encodedPath\nDeletionDate=2026-12-11T00:00:00\n',
        );
      final library = LocalLibrary(
        settingsPath: p.join(directory.path, 'settings.json'),
        trashRoot: trashRoot.path,
      );
      final entry = (await library.listTrash(root.path)).single;

      await library.deleteTrashEntry(entry, root.path);

      expect(await trashedFolder.exists(), isFalse);
      expect(await infoFile.exists(), isFalse);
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
        final requestBodies = <String>[];
        final client = MockClient((request) async {
          requests.add(request.url.path);
          requestBodies.add(request.body);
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
        final store = ChatStore(databasePath: '${directory.path}/chat.sqlite3');
        await store.saveMediaAnalysis(
          MediaAnalysis(
            path: beach.path,
            originalName: beach.name,
            signature: mediaSignature(beach),
            description: 'Sunset over the ocean with warm orange light.',
            subject: 'Ocean at sunset.',
            visualPrompt: 'Wide sunset photograph, horizon low in frame, warm natural light.',
            composition: 'Wide framing with the horizon below center.',
            lighting: 'Soft golden-hour backlight.',
            colorPalette: 'Warm orange, deep blue, and black silhouettes.',
            cameraPerspective: 'Wide eye-level view.',
            textureDetails:
                'Fine wave highlights and a crisp railing silhouette.',
            sceneTags: const ['beach', 'ocean', 'sunset'],
            poseTags: const ['standing by a railing'],
            clothingTags: const ['dark jacket'],
            expressionTags: const ['looking away'],
            subjectTags: const ['person', 'long dark hair'],
            suggestedName: 'sunset-ocean',
            tags: const ['sunset', 'ocean'],
            confidence: 0.9,
            photorealismScore: 0.96,
            visualQualityScore: 0.88,
            error: null,
            analyzedAt: '2026-12-08T00:00:00.000Z',
          ),
        );
        final service = GeminiService(
          library,
          chatStore: store,
          client: client,
        );

        final matches = await service.retrieveRelevantAssets('ocean beach', [
          beach,
          cat,
        ]);

        expect(matches, [beach]);
        expect(requests, hasLength(2));
        expect(await library.readSemanticIndex(), contains(beach.path));
        expect(requestBodies.first, contains('Sunset over the ocean'));
        expect(requestBodies.first, contains('photorealistic visual prompt'));
        expect(requestBodies.first, contains('scene/location tags: beach'));
        await store.close();
      },
    );

    test(
      'ranks references by requested scene pose and clothing tags',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'gallery-tag-matching-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final library = LocalLibrary(
          settingsPath: '${directory.path}/settings.json',
        );
        await library.saveApiKeys(['test-key']);
        final store = ChatStore(databasePath: '${directory.path}/chat.sqlite3');
        final matching = MediaAsset(
          path: '${directory.path}/matching.jpg',
          name: 'portrait-a.jpg',
          kind: MediaKind.photo,
          size: 12,
          modifiedAt: DateTime.utc(2025),
        );
        final unrelated = MediaAsset(
          path: '${directory.path}/unrelated.jpg',
          name: 'portrait-b.jpg',
          kind: MediaKind.photo,
          size: 12,
          modifiedAt: DateTime.utc(2025),
        );
        for (final (asset, scene, pose, clothing) in [
          (matching, ['bedroom'], ['smiling at camera'], ['crop top']),
          (unrelated, ['forest'], ['walking away'], ['winter coat']),
        ]) {
          await store.saveMediaAnalysis(
            MediaAnalysis(
              path: asset.path,
              originalName: asset.name,
              signature: mediaSignature(asset),
              description: 'A portrait photo.',
              suggestedName: asset.name,
              tags: const ['portrait'],
              sceneTags: scene,
              poseTags: pose,
              clothingTags: clothing,
              expressionTags: const ['smiling'],
              subjectTags: const ['person'],
              confidence: 0.9,
              photorealismScore: 0.9,
              visualQualityScore: 0.9,
              error: null,
              analyzedAt: '2026-12-08T00:00:00.000Z',
            ),
          );
        }
        final service = GeminiService(
          library,
          chatStore: store,
          client: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            if (request.url.path.endsWith(':batchEmbedContents')) {
              final batch = body['requests'] as List;
              return http.Response(
                jsonEncode({
                  'embeddings': [
                    for (final _ in batch)
                      {
                        'values': [1.0, 0.0],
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
          }),
        );

        final results = await service.retrieveRelevantAssets(
          'smiling in a bedroom wearing a crop top',
          [unrelated, matching],
          preferPhotorealisticReferences: true,
        );

        expect(results, [matching, unrelated]);
        await store.close();
      },
    );

    test('analyzes a photo and validates structured Gemini output', () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-media-analysis-api-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final library = LocalLibrary(
        settingsPath: '${directory.path}/settings.json',
      );
      await library.saveApiKeys(['test-key']);
      final photo = File('${directory.path}/photo.jpg')
        ..writeAsBytesSync([1, 2, 3]);
      final asset = await MediaAsset.fromFile(photo);
      Map<String, dynamic>? requestBody;
      final service = GeminiService(
        library,
        client: MockClient((request) async {
          requestBody = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {
                        'text': jsonEncode({
                          'description': 'A red boat on a quiet lake.',
                          'subject': 'A small red boat on a lake.',
                          'visual_prompt': 'A red boat centered on calm water in soft morning light.',
                          'composition':
                              'Centered subject with water filling the frame.',
                          'lighting': 'Soft diffuse morning light.',
                          'color_palette':
                              'Muted blue water and a bright red boat.',
                          'camera_perspective': 'Low eye-level viewpoint.',
                          'texture_details': 'Subtle ripples and visible painted boat texture.',
                          'scene_tags': ['lake', 'outdoors'],
                          'pose_tags': [],
                          'clothing_tags': [],
                          'expression_tags': [],
                          'subject_tags': ['boat'],
                          'suggested_filename': 'red-boat-on-lake',
                          'tags': ['boat', 'lake', 'red'],
                          'confidence': 0.92,
                          'photorealism_score': 0.94,
                          'visual_quality_score': 0.87,
                        }),
                      },
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }),
      );

      final analysis = await service.analyzeMedia(asset);

      expect(analysis.description, 'A red boat on a quiet lake.');
      expect(analysis.visualPrompt, contains('soft morning light'));
      expect(analysis.suggestedName, 'red-boat-on-lake');
      expect(analysis.tags, ['boat', 'lake', 'red']);
      expect(analysis.confidence, 0.92);
      expect(analysis.photorealismScore, 0.94);
      expect(analysis.visualQualityScore, 0.87);
      expect(analysis.sceneTags, ['lake', 'outdoors']);
      final parts =
          ((requestBody!['contents'] as List).single['parts'] as List);
      expect(parts, hasLength(2));
      final inlineData =
          (parts[1] as Map<String, dynamic>)['inlineData']
              as Map<String, dynamic>;
      expect(inlineData['mimeType'], 'image/jpeg');
      expect(inlineData['data'], base64Encode([1, 2, 3]));
    });

    test(
      'generation separates identity and realistic style references',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'gallery-image-generation-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final library = LocalLibrary(
          settingsPath: '${directory.path}/settings.json',
        );
        await library.saveApiKeys(['test-key']);
        final chatStore = ChatStore(
          databasePath: '${directory.path}/chat.sqlite3',
        );
        final identity = File('${directory.path}/person.jpg')
          ..writeAsBytesSync([11, 12, 13]);
        final style = File('${directory.path}/style.jpg')
          ..writeAsBytesSync([21, 22, 23]);
        final styleAsset = await MediaAsset.fromFile(style);
        await chatStore.saveMediaAnalysis(
          MediaAnalysis(
            path: styleAsset.path,
            originalName: styleAsset.name,
            signature: mediaSignature(styleAsset),
            description: 'A crisp natural-light portrait.',
            subject: 'A person outdoors.',
            visualPrompt: 'Natural portrait with realistic skin texture.',
            composition: 'Face framed with shallow background depth.',
            lighting: 'Soft window light.',
            colorPalette: 'Neutral skin tones and green background.',
            cameraPerspective: 'Eye-level portrait.',
            textureDetails: 'Natural skin and hair detail.',
            sceneTags: const ['bedroom'],
            poseTags: const ['looking at camera'],
            clothingTags: const ['soft top'],
            expressionTags: const ['smiling'],
            subjectTags: const ['person', 'long dark hair'],
            suggestedName: 'natural-light-portrait',
            tags: const ['portrait', 'photorealistic', 'reference-worthy'],
            confidence: 0.94,
            photorealismScore: 0.95,
            visualQualityScore: 0.9,
            error: null,
            analyzedAt: '2026-12-08T00:00:00.000Z',
          ),
        );
        final requestBodies = <String, Map<String, dynamic>>{};
        final service = GeminiService(
          library,
          chatStore: chatStore,
          client: MockClient((request) async {
            if (request.url.path.endsWith(':generateContent')) {
              requestBodies['chat'] =
                  jsonDecode(request.body) as Map<String, dynamic>;
              return http.Response(
                jsonEncode({
                  'candidates': [
                    {
                      'content': {
                        'parts': [
                          {
                            'functionCall': {
                              'name': 'generate_image',
                              'args': {
                                'prompt':
                                    'Realistic portrait in golden-hour light',
                              },
                            },
                          },
                        ],
                      },
                    },
                  ],
                }),
                200,
              );
            }
            requestBodies['image'] =
                jsonDecode(request.body) as Map<String, dynamic>;
            return http.Response(
              jsonEncode({
                'output_image': {
                  'data': base64Encode([99, 98, 97]),
                  'mime_type': 'image/png',
                },
              }),
              200,
            );
          }),
        );

        final reply = await service.chat(
          prompt: 'Create a realistic image using this same person.',
          history: const [],
          attachmentPaths: [identity.path],
          root: directory.path,
          ragAssets: [styleAsset],
        );

        final systemInstruction =
            requestBodies['chat']!['systemInstruction']['parts'][0]['text']
                as String;
        final imageInput = requestBodies['image']!['input'] as List;
        final imagePrompt =
            (imageInput.first as Map<String, dynamic>)['text'] as String;
        expect(
          systemInstruction,
          contains('preserve their visible facial geometry'),
        );
        expect(imagePrompt, contains('primary identity/subject references'));
        expect(
          imagePrompt,
          contains('Gallery photographs selected for strong photorealism'),
        );
        expect(imageInput, hasLength(3));
        expect(
          (imageInput[1] as Map<String, dynamic>)['data'],
          base64Encode([11, 12, 13]),
        );
        expect(
          (imageInput[2] as Map<String, dynamic>)['data'],
          base64Encode([21, 22, 23]),
        );
        expect(reply.generated?.kind, MediaKind.generated);
        expect(
          reply.generated?.path,
          startsWith('${directory.path}/generate/'),
        );
        expect(await File(reply.generated!.path).readAsBytes(), [99, 98, 97]);
        expect(await chatStore.loadMediaReferenceUsage(), {styleAsset.path: 1});
        await chatStore.close();
      },
    );
  });

  test(
    'purges AI analysis, embedding, and attachment references on lock',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-locked-ai-purge-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = ChatStore(databasePath: '${directory.path}/chat.sqlite3');
      const lockedPath = '/media/.locked/private.jpg';
      const otherPath = '/media/public.jpg';
      final lockedMessage = await store.addMessage(
        role: 'user',
        content: 'Describe the private photo',
        mediaPaths: const [lockedPath],
      );
      final otherMessage = await store.addMessage(
        role: 'user',
        content: 'Describe the public photo',
        mediaPaths: const [otherPath],
      );
      await store.saveMessageEmbedding(
        message: lockedMessage,
        indexedContent: 'private photo description',
        values: const [1, 0],
      );
      await store.saveMessageEmbedding(
        message: otherMessage,
        indexedContent: 'public photo description',
        values: const [0, 1],
      );
      await store.saveMediaAnalysis(
        const MediaAnalysis(
          path: lockedPath,
          originalName: 'private.jpg',
          signature: '1:1',
          description: 'Private AI description',
          suggestedName: null,
          tags: ['private'],
          confidence: 0.9,
          error: null,
          analyzedAt: '2026-12-09T00:00:00.000Z',
        ),
      );
      await store.recordMediaReferencesUsed([lockedPath, otherPath]);

      await store.removeMediaReferences([lockedPath]);

      final messages = await store.loadMessages();
      final embeddings = await store.loadMessageEmbeddings();
      expect(messages.first.mediaPaths, isEmpty);
      expect(messages.last.mediaPaths, [otherPath]);
      expect(embeddings.keys, contains(otherMessage.id));
      expect(embeddings.keys, isNot(contains(lockedMessage.id)));
      expect(await store.loadMediaAnalyses(), isEmpty);
      expect(await store.loadMediaReferenceUsage(), {otherPath: 1});
      await store.close();
    },
  );

  test('scans nested media and marks generated images', () async {
    final directory = await Directory.systemTemp.createTemp('gallery-scan-');
    addTearDown(() => directory.delete(recursive: true));
    final generated = Directory('${directory.path}/generate')..createSync();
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

  test('does not scan media inside the locked directory', () async {
    final directory = await Directory.systemTemp.createTemp(
      'gallery-locked-scan-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final locked = Directory('${directory.path}/.locked/nested')
      ..createSync(recursive: true);
    final visible = File('${directory.path}/visible.jpg')
      ..writeAsBytesSync([1]);
    File('${locked.path}/private.png').writeAsBytesSync([1]);

    final assets = await LocalLibrary(
      settingsPath: '${directory.path}/settings.json',
    ).scan(directory.path);

    expect(assets.map((asset) => asset.path), [visible.path]);
  });

  test('watches media changes in nested library folders', () async {
    final directory = await Directory.systemTemp.createTemp(
      'gallery-watch-nested-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final nested = Directory('${directory.path}/nested/deeper')
      ..createSync(recursive: true);
    final locked = Directory('${directory.path}/.locked/nested')
      ..createSync(recursive: true);
    final mediaFile = File('${nested.path}/photo.jpg');
    final lockedFile = File('${locked.path}/private.jpg');
    final event = Completer<FileSystemEvent>();
    final lockedEvents = <FileSystemEvent>[];
    final subscription =
        LocalLibrary(settingsPath: '${directory.path}/settings.json')
            .watchRoot(directory.path)
            .listen((change) {
              if (change.path == mediaFile.path && !event.isCompleted) {
                event.complete(change);
              }
              if (change.path == lockedFile.path) lockedEvents.add(change);
            });
    addTearDown(subscription.cancel);

    await lockedFile.writeAsBytes([1]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(lockedEvents, isEmpty);
    await mediaFile.writeAsBytes([1]);

    expect(
      (await event.future.timeout(const Duration(seconds: 3))).path,
      mediaFile.path,
    );
  });

  test(
    'starts watching nested folders created after the root watcher',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-watch-new-folder-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final newParent = Directory('${directory.path}/new');
      final nested = Directory('${newParent.path}/nested');
      final mediaFile = File('${nested.path}/photo.jpg');
      final parentEvent = Completer<FileSystemEvent>();
      final directoryEvent = Completer<FileSystemEvent>();
      final fileEvent = Completer<FileSystemEvent>();
      final subscription =
          LocalLibrary(settingsPath: '${directory.path}/settings.json')
              .watchRoot(directory.path)
              .listen((change) {
                if (change.path == newParent.path && !parentEvent.isCompleted) {
                  parentEvent.complete(change);
                }
                if (change.path == nested.path && !directoryEvent.isCompleted) {
                  directoryEvent.complete(change);
                }
                if (change.path == mediaFile.path && !fileEvent.isCompleted) {
                  fileEvent.complete(change);
                }
              });
      addTearDown(subscription.cancel);

      await newParent.create();
      await parentEvent.future.timeout(const Duration(seconds: 3));
      await nested.create();
      await directoryEvent.future.timeout(const Duration(seconds: 3));
      await mediaFile.writeAsBytes([1]);

      expect(
        (await fileEvent.future.timeout(const Duration(seconds: 3))).path,
        mediaFile.path,
      );
    },
  );

  test('watches and lists nested Locked Folder media only', () async {
    final directory = await Directory.systemTemp.createTemp(
      'gallery-watch-locked-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final nested = Directory('${directory.path}/.locked/nested')
      ..createSync(recursive: true);
    final library = LocalLibrary(
      settingsPath: '${directory.path}/settings.json',
    );
    final mediaFile = File('${nested.path}/private.jpg');
    final event = Completer<FileSystemEvent>();
    final outsideEvents = <FileSystemEvent>[];
    final events = await library.watchLocked(directory.path);
    final subscription = events.listen((change) {
      if (change.path == mediaFile.path && !event.isCompleted) {
        event.complete(change);
      } else {
        outsideEvents.add(change);
      }
    });
    addTearDown(subscription.cancel);

    await File('${directory.path}/visible.jpg').writeAsBytes([1]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(outsideEvents, isEmpty);
    await mediaFile.writeAsBytes([1]);

    expect(
      (await event.future.timeout(const Duration(seconds: 3))).path,
      mediaFile.path,
    );
    expect(
      (await library.listLocked(
        directory.path,
        unlocked: true,
      )).map((asset) => asset.path),
      [mediaFile.path],
    );
  });

  test('moves media into and restores it from the locked directory', () async {
    final directory = await Directory.systemTemp.createTemp(
      'gallery-locked-move-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final settings = '${directory.path}/settings.json';
    final source = File('${directory.path}/photo.jpg')..writeAsBytesSync([1]);
    final library = LocalLibrary(settingsPath: settings);
    final asset = await MediaAsset.fromFile(source, root: directory.path);

    final moved = await library.moveToLocked(asset, directory.path);
    expect(moved.path, startsWith('${directory.path}/.locked/'));
    expect(await File(moved.path).readAsBytes(), [1]);
    File('${directory.path}/photo.jpg').writeAsBytesSync([2]);
    expect(
      (await library.listLocked(
        directory.path,
        unlocked: true,
      )).map((item) => item.path),
      [moved.path],
    );

    final restored = await library.restoreFromLocked(moved, directory.path);
    expect(restored.path, '${directory.path}/photo (1).jpg');
    expect(await File(restored.path).readAsBytes(), [1]);
    expect(await File(source.path).readAsBytes(), [2]);
  });

  test('rejects Locked Folder symlinks and non-directory paths', () async {
    for (final useSymlink in [false, true]) {
      final directory = await Directory.systemTemp.createTemp(
        'gallery-locked-invalid-path-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final lockedPath = p.join(directory.path, '.locked');
      if (useSymlink) {
        final outside = Directory(p.join(directory.path, 'outside'))
          ..createSync();
        await Link(lockedPath).create(outside.path);
      } else {
        File(lockedPath).writeAsStringSync('not a folder');
      }
      final source = File(p.join(directory.path, 'photo.jpg'))
        ..writeAsBytesSync([1]);
      final library = LocalLibrary(
        settingsPath: p.join(directory.path, 'settings.json'),
      );
      final asset = await MediaAsset.fromFile(source, root: directory.path);

      await expectLater(
        library.moveToLocked(asset, directory.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(await source.exists(), isTrue);
    }
  });

  test('keeps duplicate filenames distinct in the locked directory', () async {
    final directory = await Directory.systemTemp.createTemp(
      'gallery-locked-collisions-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final firstFile = File('${directory.path}/first/photo.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync([1]);
    final secondFile = File('${directory.path}/second/photo.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync([2]);
    final library = LocalLibrary(
      settingsPath: '${directory.path}/settings.json',
    );
    final first = await MediaAsset.fromFile(firstFile, root: directory.path);
    final second = await MediaAsset.fromFile(secondFile, root: directory.path);

    final movedFirst = await library.moveToLocked(first, directory.path);
    final movedSecond = await library.moveToLocked(second, directory.path);

    expect(p.basename(movedFirst.path), 'photo.jpg');
    expect(p.basename(movedSecond.path), 'photo (1).jpg');
    expect(await File(movedFirst.path).readAsBytes(), [1]);
    expect(await File(movedSecond.path).readAsBytes(), [2]);
    await expectLater(
      library.listLocked(directory.path, unlocked: false),
      throwsStateError,
    );
  });

  test('persists favorite media paths alongside other settings', () async {
    final directory = await Directory.systemTemp.createTemp(
      'gallery-favorites-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final settingsPath = '${directory.path}/settings.json';
    final library = LocalLibrary(settingsPath: settingsPath);
    final favoritePaths = [
      '${directory.path}/second.jpg',
      '${directory.path}/nested/../first.png',
      '${directory.path}/second.jpg',
    ];

    await library.saveRoot(directory.path);
    await library.saveFavoritePaths(favoritePaths);

    final reopened = LocalLibrary(settingsPath: settingsPath);
    expect(await reopened.readFavoritePaths(), [
      '${directory.path}/first.png',
      '${directory.path}/second.jpg',
    ]);
    expect(await reopened.readRoot(), directory.path);
  });

  test('serializes concurrent favorite and settings writes', () async {
    final directory = await Directory.systemTemp.createTemp(
      'gallery-favorite-writes-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final library = LocalLibrary(
      settingsPath: '${directory.path}/settings.json',
    );
    final earlierFavorite = '${directory.path}/earlier.jpg';
    final laterFavorite = '${directory.path}/later.jpg';

    await Future.wait([
      library.saveFavoritePaths([earlierFavorite]),
      library.saveApiKeys(['test-key']),
      library.saveRoot(directory.path),
      library.saveFavoritePaths([laterFavorite]),
    ]);

    expect(await library.readFavoritePaths(), [laterFavorite]);
    expect(await library.readApiKeys(), ['test-key']);
    expect(await library.readRoot(), directory.path);
  });

  test('rejects malformed saved favorite paths', () async {
    final directory = await Directory.systemTemp.createTemp(
      'gallery-invalid-favorites-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final settings = File('${directory.path}/settings.json')
      ..writeAsStringSync('{"favoriteMediaPaths":["/valid.jpg", 2]}');
    final library = LocalLibrary(settingsPath: settings.path);

    await expectLater(library.readFavoritePaths(), throwsFormatException);
  });

  test('stores only a salted hash for a locked-folder PIN', () async {
    final directory = await Directory.systemTemp.createTemp(
      'gallery-locked-pin-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final settings = File('${directory.path}/settings.json');
    final library = LocalLibrary(settingsPath: settings.path);

    expect(await library.hasLockedPin(), isFalse);
    await library.saveLockedPin('4826');

    expect(await library.hasLockedPin(), isTrue);
    expect(await library.verifyLockedPin('4826'), isTrue);
    expect(await library.verifyLockedPin('1111'), isFalse);
    final savedSettings = await settings.readAsString();
    expect(savedSettings, contains('lockedPinSalt'));
    expect(savedSettings, contains('lockedPinHash'));
    expect(savedSettings, isNot(contains('"4826"')));
  });
}
