import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
        version: 2,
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
        },
        onUpgrade: (db, oldVersion, newVersion) async {
          if (oldVersion < 2) await _createEmbeddingsTable(db);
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
