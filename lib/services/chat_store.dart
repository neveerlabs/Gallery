import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../models/media_analysis.dart';
import '../models/media_asset.dart';

class ChatRecord {
  const ChatRecord({
    required this.id,
    required this.role,
    required this.content,
    required this.timestamp,
    required this.createdAtUtc,
    this.mediaPaths = const [],
    this.generated,
  });

  final String id;
  final String role;
  final String content;
  final int timestamp;
  final String createdAtUtc;
  final List<String> mediaPaths;
  final MediaAsset? generated;
}

class ChatEmbedding {
  const ChatEmbedding({required this.contentHash, required this.values});

  final String contentHash;
  final List<double> values;
}

class ChatStore {
  ChatStore({String? databasePath})
    : _databasePath = databasePath ?? _defaultDatabasePath();

  final String _databasePath;
  Future<Database>? _databaseFuture;

  Future<Database> get _database => _databaseFuture ??= _open();

  static String _defaultDatabasePath() {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      throw StateError('Cannot locate your home folder.');
    }
    final dataHome = Platform.environment['XDG_DATA_HOME'];
    final dataRoot = dataHome == null || dataHome.isEmpty
        ? p.join(home, '.local', 'share')
        : dataHome;
    return p.join(dataRoot, 'gallery', 'chat.sqlite3');
  }

  Future<Database> _open() async {
    sqfliteFfiInit();
    final file = File(_databasePath);
    await file.parent.create(recursive: true);
    final chmodDirectory = await Process.run('chmod', [
      '700',
      file.parent.path,
    ]);
    if (chmodDirectory.exitCode != 0) {
      throw FileSystemException(
        'Could not secure Gallery chat storage.',
        file.parent.path,
      );
    }

    final database = await databaseFactoryFfi.openDatabase(
      _databasePath,
      options: OpenDatabaseOptions(
        version: 7,
        onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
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
          await db.execute(
            'CREATE INDEX messages_timestamp_idx ON messages(timestamp, id)',
          );
          await _createEmbeddingsTable(db);
          await _createMediaAnalysesTable(db);
          await _createMediaReferenceUsageTable(db);
        },
        onUpgrade: (db, oldVersion, newVersion) async {
          if (oldVersion < 2) await _createEmbeddingsTable(db);
          if (oldVersion < 3) {
            await _createMediaAnalysesTable(db);
          } else if (oldVersion < 4) {
            await db.execute(
              'ALTER TABLE media_analyses ADD COLUMN original_name TEXT',
            );
          }
          if (oldVersion >= 3 && oldVersion < 5) {
            await _addMediaAnalysisDetailColumns(db);
          }
          if (oldVersion >= 3 && oldVersion < 6) {
            await _addMediaAnalysisTagColumns(db);
          }
          if (oldVersion < 7) await _createMediaReferenceUsageTable(db);
        },
      ),
    );
    final chmodDatabase = await Process.run('chmod', ['600', _databasePath]);
    if (chmodDatabase.exitCode != 0) {
      await database.close();
      throw FileSystemException(
        'Could not secure Gallery chat database.',
        _databasePath,
      );
    }
    return database;
  }

  Future<List<ChatRecord>> loadMessages() async {
    final rows = await (await _database).query(
      'messages',
      orderBy: 'timestamp ASC, rowid ASC',
    );
    return rows.map(_recordFromRow).toList(growable: true);
  }

  Future<Map<String, ChatEmbedding>> loadMessageEmbeddings() async {
    final rows = await (await _database).query('message_embeddings');
    final embeddings = <String, ChatEmbedding>{};
    for (final row in rows) {
      final values = jsonDecode(row['vector_json']! as String);
      if (values is! List) continue;
      embeddings[row['message_id']! as String] = ChatEmbedding(
        contentHash: row['content_hash']! as String,
        values: values
            .whereType<num>()
            .map((value) => value.toDouble())
            .toList(),
      );
    }
    return embeddings;
  }

  Future<void> saveMessageEmbedding({
    required ChatRecord message,
    required String indexedContent,
    required List<double> values,
  }) async {
    await (await _database).insert('message_embeddings', {
      'message_id': message.id,
      'content_hash': _contentHash(indexedContent),
      'vector_json': jsonEncode(values),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<Map<String, MediaAnalysis>> loadMediaAnalyses() async {
    final rows = await (await _database).query('media_analyses');
    return {
      for (final row in rows)
        row['path']! as String: MediaAnalysis.fromRow(row),
    };
  }

  Future<void> saveMediaAnalysis(MediaAnalysis analysis) async {
    await (await _database).insert('media_analyses', {
      'path': analysis.path,
      'original_name': analysis.originalName,
      'signature': analysis.signature,
      'description': analysis.description,
      'subject': analysis.subject,
      'visual_prompt': analysis.visualPrompt,
      'composition': analysis.composition,
      'lighting': analysis.lighting,
      'color_palette': analysis.colorPalette,
      'camera_perspective': analysis.cameraPerspective,
      'texture_details': analysis.textureDetails,
      'scene_tags_json': jsonEncode(analysis.sceneTags),
      'pose_tags_json': jsonEncode(analysis.poseTags),
      'clothing_tags_json': jsonEncode(analysis.clothingTags),
      'expression_tags_json': jsonEncode(analysis.expressionTags),
      'subject_tags_json': jsonEncode(analysis.subjectTags),
      'suggested_name': analysis.suggestedName,
      'tags_json': jsonEncode(analysis.tags),
      'confidence': analysis.confidence,
      'photorealism_score': analysis.photorealismScore,
      'visual_quality_score': analysis.visualQualityScore,
      'error': analysis.error,
      'analyzed_at': analysis.analyzedAt,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<Map<String, int>> loadMediaReferenceUsage() async {
    final rows = await (await _database).query(
      'media_reference_usage',
      columns: ['path', 'use_count'],
    );
    return {
      for (final row in rows) row['path']! as String: row['use_count']! as int,
    };
  }

  Future<void> recordMediaReferencesUsed(Iterable<String> paths) async {
    final uniquePaths = paths.toSet();
    if (uniquePaths.isEmpty) return;
    final database = await _database;
    final usedAt = DateTime.now().toUtc().toIso8601String();
    await database.transaction((transaction) async {
      for (final path in uniquePaths) {
        await transaction.rawInsert(
          '''
          INSERT INTO media_reference_usage (path, use_count, last_used_at)
          VALUES (?, 1, ?)
          ON CONFLICT(path) DO UPDATE SET
            use_count = use_count + 1,
            last_used_at = excluded.last_used_at
          ''',
          [path, usedAt],
        );
      }
    });
  }

  Future<void> replaceMediaPath(String oldPath, String newPath) async {
    final database = await _database;
    await database.transaction((transaction) async {
      final rows = await transaction.query(
        'messages',
        columns: ['id', 'media'],
        where: 'media IS NOT NULL',
      );
      for (final row in rows) {
        final value = row['media'];
        if (value is! String) continue;
        final decoded = jsonDecode(value);
        if (decoded is! Map<String, dynamic>) continue;
        var changed = false;
        final attachments = decoded['attachments'];
        if (attachments is List) {
          decoded['attachments'] = attachments.map((path) {
            if (path == oldPath) {
              changed = true;
              return newPath;
            }
            return path;
          }).toList();
        }
        final generated = decoded['generated'];
        if (generated is Map<String, dynamic> && generated['path'] == oldPath) {
          generated['path'] = newPath;
          generated['name'] = newPath.split(Platform.pathSeparator).last;
          changed = true;
        }
        if (changed) {
          await transaction.update(
            'messages',
            {'media': jsonEncode(decoded)},
            where: 'id = ?',
            whereArgs: [row['id']],
          );
        }
      }
      await transaction.delete(
        'media_analyses',
        where: 'path = ?',
        whereArgs: [oldPath],
      );
      await transaction.update(
        'media_reference_usage',
        {'path': newPath},
        where: 'path = ?',
        whereArgs: [oldPath],
      );
    });
  }

  Future<Map<String, String>> captureMediaReferences(
    Iterable<String> paths,
  ) async {
    final selectedPaths = paths.toSet();
    if (selectedPaths.isEmpty) return const {};
    final rows = await (await _database).query(
      'messages',
      columns: ['id', 'media'],
      where: 'media IS NOT NULL',
    );
    final snapshot = <String, String>{};
    for (final row in rows) {
      final messageId = row['id'];
      final rawMedia = row['media'];
      if (messageId is! String || rawMedia is! String) continue;
      final decoded = jsonDecode(rawMedia);
      if (decoded is! Map<String, dynamic>) continue;
      final attachments = decoded['attachments'];
      final hasAttachment =
          attachments is List &&
          attachments.any((path) => selectedPaths.contains(path));
      final generated = decoded['generated'];
      final hasGenerated =
          generated is Map<String, dynamic> &&
          selectedPaths.contains(generated['path']);
      if (hasAttachment || hasGenerated) snapshot[messageId] = rawMedia;
    }
    return snapshot;
  }

  Future<void> restoreMediaReferences(Map<String, String> snapshot) async {
    if (snapshot.isEmpty) return;
    final database = await _database;
    await database.transaction((transaction) async {
      for (final entry in snapshot.entries) {
        await transaction.update(
          'messages',
          {'media': entry.value},
          where: 'id = ?',
          whereArgs: [entry.key],
        );
      }
    });
  }

  Future<void> removeMediaReferences(Iterable<String> paths) async {
    final removedPaths = paths.toSet();
    if (removedPaths.isEmpty) return;
    final database = await _database;
    await database.transaction((transaction) async {
      final rows = await transaction.query(
        'messages',
        columns: ['id', 'media'],
        where: 'media IS NOT NULL',
      );
      final messagesWithRemovedMedia = <String>[];
      for (final row in rows) {
        final value = row['media'];
        if (value is! String) continue;
        final decoded = jsonDecode(value);
        if (decoded is! Map<String, dynamic>) continue;
        var changed = false;
        final attachments = decoded['attachments'];
        if (attachments is List) {
          final filtered = attachments
              .where((path) => !removedPaths.contains(path))
              .toList();
          changed = filtered.length != attachments.length;
          decoded['attachments'] = filtered;
        }
        final generated = decoded['generated'];
        if (generated is Map<String, dynamic> &&
            removedPaths.contains(generated['path'])) {
          decoded.remove('generated');
          changed = true;
        }
        if (!changed) continue;
        final media =
            decoded['attachments'] is List &&
                (decoded['attachments'] as List).isNotEmpty ||
            decoded.containsKey('generated');
        await transaction.update(
          'messages',
          {'media': media ? jsonEncode(decoded) : null},
          where: 'id = ?',
          whereArgs: [row['id']],
        );
        messagesWithRemovedMedia.add(row['id']! as String);
      }
      for (final messageId in messagesWithRemovedMedia) {
        await transaction.delete(
          'message_embeddings',
          where: 'message_id = ?',
          whereArgs: [messageId],
        );
      }
      for (final path in removedPaths) {
        await transaction.delete(
          'media_analyses',
          where: 'path = ?',
          whereArgs: [path],
        );
        await transaction.delete(
          'media_reference_usage',
          where: 'path = ?',
          whereArgs: [path],
        );
      }
    });
  }

  Future<ChatRecord> addMessage({
    required String role,
    required String content,
    List<String> mediaPaths = const [],
    MediaAsset? generated,
  }) async {
    if (role != 'user' && role != 'model') {
      throw ArgumentError.value(role, 'role', 'Must be user or model.');
    }
    final now = DateTime.now();
    final id = _newId();
    final record = ChatRecord(
      id: id,
      role: role,
      content: content,
      timestamp: now.millisecondsSinceEpoch,
      createdAtUtc: now.toUtc().toIso8601String(),
      mediaPaths: List.unmodifiable(mediaPaths),
      generated: generated,
    );
    await (await _database).insert('messages', {
      'id': record.id,
      'role': record.role,
      'content': record.content,
      'timestamp': record.timestamp,
      'created_at_utc': record.createdAtUtc,
      'media': _encodeMedia(record),
    });
    return record;
  }

  Future<void> updateContent(String id, String content) async {
    final changed = await (await _database).update(
      'messages',
      {'content': content},
      where: 'id = ?',
      whereArgs: [id],
    );
    if (changed != 1) {
      throw StateError('Could not update chat message $id.');
    }
  }

  Future<void> close() async {
    final pending = _databaseFuture;
    _databaseFuture = null;
    if (pending != null) await (await pending).close();
  }

  String? _encodeMedia(ChatRecord record) {
    if (record.mediaPaths.isEmpty && record.generated == null) return null;
    return jsonEncode({
      'attachments': record.mediaPaths,
      if (record.generated != null)
        'generated': {
          'path': record.generated!.path,
          'name': record.generated!.name,
          'size': record.generated!.size,
          'modifiedAt': record.generated!.modifiedAt.toIso8601String(),
        },
    });
  }

  static Future<void> _createEmbeddingsTable(DatabaseExecutor db) =>
      db.execute('''
        CREATE TABLE message_embeddings (
          message_id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
          content_hash TEXT NOT NULL,
          vector_json TEXT NOT NULL
        )
      ''');

  static Future<void> _createMediaAnalysesTable(DatabaseExecutor db) =>
      db.execute('''
        CREATE TABLE media_analyses (
          path TEXT PRIMARY KEY,
          original_name TEXT,
          signature TEXT NOT NULL,
          description TEXT,
          subject TEXT,
          visual_prompt TEXT,
          composition TEXT,
          lighting TEXT,
          color_palette TEXT,
          camera_perspective TEXT,
          texture_details TEXT,
          scene_tags_json TEXT NOT NULL DEFAULT '[]',
          pose_tags_json TEXT NOT NULL DEFAULT '[]',
          clothing_tags_json TEXT NOT NULL DEFAULT '[]',
          expression_tags_json TEXT NOT NULL DEFAULT '[]',
          subject_tags_json TEXT NOT NULL DEFAULT '[]',
          suggested_name TEXT,
          tags_json TEXT NOT NULL,
          confidence REAL,
          photorealism_score REAL,
          visual_quality_score REAL,
          error TEXT,
          analyzed_at TEXT NOT NULL
        )
      ''');

  static Future<void> _addMediaAnalysisDetailColumns(
    DatabaseExecutor db,
  ) async {
    for (final column in const [
      'subject TEXT',
      'visual_prompt TEXT',
      'composition TEXT',
      'lighting TEXT',
      'color_palette TEXT',
      'camera_perspective TEXT',
      'texture_details TEXT',
      'photorealism_score REAL',
      'visual_quality_score REAL',
    ]) {
      await db.execute('ALTER TABLE media_analyses ADD COLUMN $column');
    }
  }

  static Future<void> _addMediaAnalysisTagColumns(DatabaseExecutor db) async {
    for (final column in const [
      "scene_tags_json TEXT NOT NULL DEFAULT '[]'",
      "pose_tags_json TEXT NOT NULL DEFAULT '[]'",
      "clothing_tags_json TEXT NOT NULL DEFAULT '[]'",
      "expression_tags_json TEXT NOT NULL DEFAULT '[]'",
      "subject_tags_json TEXT NOT NULL DEFAULT '[]'",
    ]) {
      await db.execute('ALTER TABLE media_analyses ADD COLUMN $column');
    }
  }

  static Future<void> _createMediaReferenceUsageTable(DatabaseExecutor db) =>
      db.execute('''
        CREATE TABLE media_reference_usage (
          path TEXT PRIMARY KEY,
          use_count INTEGER NOT NULL DEFAULT 0,
          last_used_at TEXT NOT NULL
        )
      ''');

  static String _contentHash(String content) =>
      sha256.convert(utf8.encode(content)).toString();

  ChatRecord _recordFromRow(Map<String, Object?> row) {
    var mediaPaths = <String>[];
    MediaAsset? generated;
    final mediaValue = row['media'];
    if (mediaValue is String) {
      final decoded = jsonDecode(mediaValue);
      if (decoded is Map<String, dynamic>) {
        final attachments = decoded['attachments'];
        if (attachments is List) {
          mediaPaths = attachments.whereType<String>().toList();
        }
        final generatedData = decoded['generated'];
        if (generatedData is Map<String, dynamic> &&
            generatedData['path'] is String &&
            generatedData['name'] is String &&
            generatedData['size'] is num &&
            generatedData['modifiedAt'] is String) {
          generated = MediaAsset(
            path: generatedData['path'] as String,
            name: generatedData['name'] as String,
            kind: MediaKind.generated,
            size: (generatedData['size'] as num).toInt(),
            modifiedAt: DateTime.parse(generatedData['modifiedAt'] as String),
          );
        }
      }
    }
    return ChatRecord(
      id: row['id']! as String,
      role: row['role']! as String,
      content: row['content']! as String,
      timestamp: row['timestamp']! as int,
      createdAtUtc: row['created_at_utc']! as String,
      mediaPaths: List.unmodifiable(mediaPaths),
      generated: generated,
    );
  }

  static String _newId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}
