import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../models/media_asset.dart';
import 'chat_store.dart';
import 'local_library.dart';

const chatModel = 'gemini-3.5-flash-lite';
const imageModel = 'gemini-nano-banana-2.1';
const geminiBase = 'https://generativelanguage.googleapis.com/v1beta';

class ChatTurn {
  const ChatTurn(this.role, this.text, {this.imagePath, this.imageBytes});

  final String role;
  final String text;
  final String? imagePath;
  final List<int>? imageBytes;
}

class PendingMediaAction {
  const PendingMediaAction.rename(this.asset, this.newName) : trash = false;
  const PendingMediaAction.trash(this.asset) : newName = null, trash = true;

  final MediaAsset asset;
  final String? newName;
  final bool trash;
}

class ChatReply {
  const ChatReply({required this.text, this.action, this.generated});

  final String text;
  final PendingMediaAction? action;
  final MediaAsset? generated;
}

class GeminiService {
  GeminiService(this._library, {this.chatStore, http.Client? client})
    : _client = client ?? http.Client();

  final LocalLibrary _library;
  final ChatStore? chatStore;
  final http.Client _client;
  var _keyOffset = 0;

  static bool shouldTryNextKey(int status) =>
      status == 401 ||
      status == 403 ||
      status == 408 ||
      status == 429 ||
      status >= 500;

  Future<List<ChatTurn>> retrieveRelevantChatHistory(
    String query,
    List<ChatRecord> messages, {
    int limit = 4,
  }) async {
    final store = chatStore;
    if (store == null) {
      throw StateError('Chat history retrieval requires a local chat store.');
    }
    if (query.trim().isEmpty || messages.isEmpty) return const [];

    final cached = await store.loadMessageEmbeddings();
    final indexed = <String, ChatEmbedding>{};
    final missing = <({ChatRecord message, String content})>[];
    for (final message in messages) {
      final content = _chatDocument(message);
      final embedding = cached[message.id];
      if (embedding != null &&
          embedding.contentHash == _chatContentHash(content)) {
        indexed[message.id] = embedding;
      } else {
        missing.add((message: message, content: content));
      }
    }

    for (var offset = 0; offset < missing.length; offset += 100) {
      final batch = missing.skip(offset).take(100).toList();
      final response = await _request(
        'models/gemini-embedding-001:batchEmbedContents',
        {
          'requests': batch
              .map(
                (item) => {
                  'model': 'models/gemini-embedding-001',
                  'taskType': 'RETRIEVAL_DOCUMENT',
                  'outputDimensionality': 768,
                  'content': {
                    'parts': [
                      {'text': item.content},
                    ],
                  },
                },
              )
              .toList(),
        },
      );
      final embeddings = response['embeddings'];
      if (embeddings is! List || embeddings.length != batch.length) {
        throw StateError(
          'Gemini returned an incomplete chat history embedding batch.',
        );
      }
      for (var index = 0; index < batch.length; index++) {
        final item = batch[index];
        final values = _embeddingValues(embeddings[index]);
        final embedding = ChatEmbedding(
          contentHash: _chatContentHash(item.content),
          values: values,
        );
        await store.saveMessageEmbedding(
          message: item.message,
          indexedContent: item.content,
          values: values,
        );
        indexed[item.message.id] = embedding;
      }
    }

    final queryResponse = await _request(
      'models/gemini-embedding-001:embedContent',
      {
        'taskType': 'RETRIEVAL_QUERY',
        'outputDimensionality': 768,
        'content': {
          'parts': [
            {'text': query},
          ],
        },
      },
    );
    final queryVector = _embeddingValues(queryResponse['embedding']);
    final ranked = <({int index, double score})>[];
    for (var index = 0; index < messages.length; index++) {
      final embedding = indexed[messages[index].id];
      if (embedding == null) continue;
      final score = _cosineSimilarity(queryVector, embedding.values);
      if (score != null && score >= 0.25) {
        ranked.add((index: index, score: score));
      }
    }
    ranked.sort((left, right) => right.score.compareTo(left.score));

    final selected = <int>{};
    for (final hit in ranked.take(limit)) {
      selected.add(hit.index);
      final message = messages[hit.index];
      final pairedIndex = message.role == 'user'
          ? hit.index + 1
          : hit.index - 1;
      if (selected.length < 8 &&
          pairedIndex >= 0 &&
          pairedIndex < messages.length) {
        final pairedRole = messages[pairedIndex].role;
        if (pairedRole != message.role) selected.add(pairedIndex);
      }
    }
    final selectedIndexes = selected.toList()..sort();
    return selectedIndexes
        .map((index) => ChatTurn(messages[index].role, messages[index].content))
        .toList(growable: false);
  }

  static String _chatDocument(ChatRecord message) {
    final attachmentNames = message.mediaPaths
        .map((path) => p.basename(path))
        .join(', ');
    final body = message.content.length > 4000
        ? message.content.substring(0, 4000)
        : message.content;
    return [
      'title: ${message.role == 'user' ? 'User message' : 'Assistant response'}',
      'text: $body',
      if (attachmentNames.isNotEmpty) 'attached media: $attachmentNames',
      if (message.generated != null)
        'generated image: ${message.generated!.name}',
    ].join(' | ');
  }

  static String _chatContentHash(String content) =>
      sha256.convert(utf8.encode(content)).toString();

  Future<List<MediaAsset>> retrieveRelevantAssets(
    String query,
    List<MediaAsset> assets,
  ) async {
    final candidates = assets.take(1000).toList(growable: false);
    if (query.trim().isEmpty || candidates.isEmpty) return const [];

    final index = await _library.readSemanticIndex();
    final activeIndex = <String, dynamic>{};
    final missing = <MediaAsset>[];
    for (final asset in candidates) {
      final signature =
          '${asset.modifiedAt.microsecondsSinceEpoch}:${asset.size}:${asset.name}';
      final cached = index[asset.path];
      if (cached is Map<String, dynamic> &&
          cached['signature'] == signature &&
          cached['values'] is List) {
        activeIndex[asset.path] = cached;
      } else {
        missing.add(asset);
      }
    }

    for (var offset = 0; offset < missing.length; offset += 100) {
      final batch = missing.skip(offset).take(100).toList();
      final response = await _request(
        'models/gemini-embedding-001:batchEmbedContents',
        {
          'requests': batch
              .map(
                (asset) => {
                  'model': 'models/gemini-embedding-001',
                  'taskType': 'RETRIEVAL_DOCUMENT',
                  'content': {
                    'parts': [
                      {
                        'text':
                            'title: ${asset.name} | text: ${p.basename(p.dirname(asset.path))} ${asset.kind.name}',
                      },
                    ],
                  },
                },
              )
              .toList(),
        },
      );
      final embeddings = response['embeddings'];
      if (embeddings is! List || embeddings.length != batch.length) {
        throw StateError('Gemini returned an incomplete semantic index batch.');
      }
      for (var index = 0; index < batch.length; index++) {
        final values = _embeddingValues(embeddings[index]);
        final asset = batch[index];
        activeIndex[asset.path] = {
          'signature':
              '${asset.modifiedAt.microsecondsSinceEpoch}:${asset.size}:${asset.name}',
          'values': values,
        };
      }
    }
    if (missing.isNotEmpty) await _library.saveSemanticIndex(activeIndex);

    final queryResponse = await _request(
      'models/gemini-embedding-001:embedContent',
      {
        'taskType': 'RETRIEVAL_QUERY',
        'content': {
          'parts': [
            {'text': query},
          ],
        },
      },
    );
    final queryVector = _embeddingValues(queryResponse['embedding']);
    final ranked = <({MediaAsset asset, double score})>[];
    for (final asset in candidates) {
      final entry = activeIndex[asset.path];
      if (entry is! Map<String, dynamic> || entry['values'] is! List) {
        continue;
      }
      final values = (entry['values'] as List)
          .whereType<num>()
          .map((value) => value.toDouble())
          .toList(growable: false);
      final score = _cosineSimilarity(queryVector, values);
      if (score != null && score >= 0.25) {
        ranked.add((asset: asset, score: score));
      }
    }
    ranked.sort((a, b) => b.score.compareTo(a.score));
    return ranked.take(12).map((item) => item.asset).toList(growable: false);
  }

  static List<double> _embeddingValues(Object? embedding) {
    if (embedding is! Map<String, dynamic> || embedding['values'] is! List) {
      throw StateError('Gemini returned an invalid embedding.');
    }
    return (embedding['values'] as List)
        .whereType<num>()
        .map((value) => value.toDouble())
        .toList(growable: false);
  }

  static double? _cosineSimilarity(List<double> left, List<double> right) {
    if (left.isEmpty || left.length != right.length) return null;
    var dot = 0.0;
    var leftNorm = 0.0;
    var rightNorm = 0.0;
    for (var index = 0; index < left.length; index++) {
      dot += left[index] * right[index];
      leftNorm += left[index] * left[index];
      rightNorm += right[index] * right[index];
    }
    if (leftNorm == 0 || rightNorm == 0) return null;
    return dot / (math.sqrt(leftNorm) * math.sqrt(rightNorm));
  }

  Future<ChatReply> chat({
    required String prompt,
    required List<ChatTurn> history,
    required List<String> attachmentPaths,
    MediaAsset? selectedAsset,
    required String? root,
    List<MediaAsset> ragAssets = const [],
  }) async {
    if (prompt.trim().isEmpty) {
      throw const FormatException('Message cannot be empty.');
    }
    final contents = <Map<String, dynamic>>[];
    for (final turn in history) {
      if (turn.text.trim().isEmpty) continue;
      contents.add({
        'role': turn.role == 'assistant' || turn.role == 'model'
            ? 'model'
            : 'user',
        'parts': [
          {'text': turn.text},
        ],
      });
    }
    var totalBytes = 0;
    final parts = <Map<String, dynamic>>[
      {'text': prompt},
    ];
    for (final path in attachmentPaths.take(5)) {
      final attachment = await _inlineMedia(
        path,
        maxBytes: 20 * 1024 * 1024 - totalBytes,
      );
      totalBytes += attachment.$2;
      parts.add(attachment.$1);
    }
    if (selectedAsset != null) {
      if (root == null) {
        throw StateError('Choose a media folder before using a selected item.');
      }
      parts.insert(0, {
        'text':
            'Selected Gallery item: ${selectedAsset.name} (${selectedAsset.kind.name}, ${selectedAsset.size} bytes).',
      });
      final attachment = await _inlineMedia(
        selectedAsset.path,
        maxBytes: 20 * 1024 * 1024 - totalBytes,
      );
      totalBytes += attachment.$2;
      parts.insert(1, attachment.$1);
    }
    if (ragAssets.isNotEmpty) {
      final ragContext = ragAssets
          .take(12)
          .map(
            (asset) =>
                '${asset.name}|${asset.kind.name}|${root == null ? asset.name : p.relative(asset.path, from: root)}|${asset.size} bytes',
          )
          .join('\n');
      parts.insert(0, {
        'text':
            'Relevant Gallery items retrieved by semantic search over filenames and parent-folder names (their image/video contents are not indexed):\n$ragContext\nUse these paths and metadata only as local retrieval context.',
      });
    }
    if (totalBytes > 20 * 1024 * 1024) {
      throw const FormatException(
        'Attachments exceed the 20 MB combined limit.',
      );
    }
    contents.add({'role': 'user', 'parts': parts});
    final response = await _request('models/$chatModel:generateContent', {
      'contents': contents,
      'tools': [
        {'functionDeclarations': _chatTools},
      ],
    });
    final candidates = response['candidates'];
    final candidate = candidates is List && candidates.isNotEmpty
        ? candidates.first
        : null;
    final content = candidate is Map<String, dynamic>
        ? candidate['content']
        : null;
    final responseParts = content is Map<String, dynamic>
        ? content['parts']
        : null;
    if (responseParts is! List) {
      throw StateError('Gemini did not return a response.');
    }
    for (final part in responseParts.whereType<Map<String, dynamic>>()) {
      final call = part['functionCall'];
      if (call is! Map<String, dynamic>) continue;
      final name = call['name'];
      final args = call['args'] is Map<String, dynamic>
          ? call['args'] as Map<String, dynamic>
          : <String, dynamic>{};
      if (name == 'generate_image') {
        if (root == null) {
          throw StateError('Choose a media folder before generating an image.');
        }
        final imagePrompt =
            args['prompt'] is String &&
                (args['prompt'] as String).trim().isNotEmpty
            ? args['prompt'] as String
            : prompt;
        final references = <String>{
          if (selectedAsset?.isPhoto ?? false) selectedAsset!.path,
          ...attachmentPaths.where(
            (path) => MediaAsset.kindForPath(path) == MediaKind.photo,
          ),
          ...ragAssets
              .where((asset) => asset.isPhoto)
              .map((asset) => asset.path),
        }.take(4).toList();
        final generated = await generateImage(imagePrompt, root, references);
        return ChatReply(
          text: 'Image created and saved to ${p.basename(root)}/Generated.',
          generated: generated,
        );
      }
      if (selectedAsset == null) continue;
      if (name == 'rename_selected_media') {
        final newName = args['new_name'];
        if (newName is! String) {
          throw StateError('Gemini proposed a rename without a filename.');
        }
        final safeName = normalizedMediaName(selectedAsset.name, newName);
        return ChatReply(
          text: 'Rename ${selectedAsset.name} to $safeName? Confirm to apply.',
          action: PendingMediaAction.rename(selectedAsset, safeName),
        );
      }
      if (name == 'move_selected_media_to_trash') {
        return ChatReply(
          text: 'Move ${selectedAsset.name} to Trash? Confirm to continue.',
          action: PendingMediaAction.trash(selectedAsset),
        );
      }
    }
    final text = responseParts
        .whereType<Map<String, dynamic>>()
        .map((part) => part['text'])
        .whereType<String>()
        .join('\n')
        .trim();
    if (text.isEmpty) throw StateError('Gemini returned no text response.');
    return ChatReply(text: text);
  }

  Future<MediaAsset> generateImage(
    String prompt,
    String root,
    List<String> referencePaths,
  ) async {
    final input = <Map<String, dynamic>>[
      {'type': 'text', 'text': prompt},
    ];
    var totalBytes = 0;
    for (final path in referencePaths.take(4)) {
      final attachment = await _inlineMedia(
        path,
        maxBytes: 20 * 1024 * 1024 - totalBytes,
      );
      if (!(attachment.$1['inlineData']?['mimeType'] as String? ?? '')
          .startsWith('image/')) {
        continue;
      }
      totalBytes += attachment.$2;
      final inline = attachment.$1['inlineData'] as Map<String, dynamic>;
      input.add({
        'type': 'image',
        'mime_type': inline['mimeType'],
        'data': inline['data'],
      });
    }
    if (totalBytes > 20 * 1024 * 1024) {
      throw const FormatException(
        'Image references exceed the 20 MB combined limit.',
      );
    }
    final response = await _request('interactions', {
      'model': imageModel,
      'input': input,
    }, interactions: true);
    final output = _findOutputImage(response);
    final encoded = output['data'];
    if (encoded is! String || encoded.isEmpty) {
      throw StateError('Gemini image response did not contain image data.');
    }
    final mime = output['mime_type'] ?? output['mimeType'] ?? 'image/png';
    final extension = switch (mime) {
      'image/jpeg' => 'jpg',
      'image/webp' => 'webp',
      _ => 'png',
    };
    final directory = Directory(p.join(root, 'Generated'));
    await directory.create(recursive: true);
    final timestamp = DateTime.now().microsecondsSinceEpoch;
    final file = File(p.join(directory.path, 'gallery-$timestamp.$extension'));
    await file.writeAsBytes(base64Decode(encoded), flush: true);
    return MediaAsset.fromFile(file, root: root);
  }

  Future<(Map<String, dynamic>, int)> _inlineMedia(
    String path, {
    required int maxBytes,
  }) async {
    final mime = mimeTypeForPath(path);
    final metadata = await File(path).stat();
    if (metadata.size > maxBytes) {
      throw const FormatException(
        'Attachments exceed the 20 MB combined limit.',
      );
    }
    final bytes = await File(path).readAsBytes();
    return (
      {
        'inlineData': {'mimeType': mime, 'data': base64Encode(bytes)},
      },
      bytes.length,
    );
  }

  Future<Map<String, dynamic>> _request(
    String endpoint,
    Map<String, dynamic> body, {
    bool interactions = false,
  }) async {
    final keys = await _library.readApiKeys();
    if (keys.isEmpty) {
      throw StateError('Add at least one Gemini API key in Settings.');
    }
    Object? lastError;
    for (var attempt = 0; attempt < keys.length; attempt++) {
      final index = (_keyOffset + attempt) % keys.length;
      final headers = <String, String>{
        'x-goog-api-key': keys[index],
        'content-type': 'application/json',
        if (interactions) 'Api-Revision': '2026-05-20',
      };
      try {
        final response = await _client
            .post(
              Uri.parse('$geminiBase/$endpoint'),
              headers: headers,
              body: jsonEncode(body),
            )
            .timeout(const Duration(seconds: 180));
        if (response.statusCode >= 200 && response.statusCode < 300) {
          final decoded = jsonDecode(response.body);
          if (decoded is! Map<String, dynamic>) {
            throw const FormatException(
              'Gemini returned an unreadable response.',
            );
          }
          _keyOffset = (index + 1) % keys.length;
          return decoded;
        }
        final payload = jsonDecode(response.body);
        final errorObject = payload is Map<String, dynamic>
            ? payload['error']
            : null;
        final reason = errorObject is Map<String, dynamic>
            ? errorObject['message'] ?? 'Gemini rejected the request.'
            : 'Gemini rejected the request.';
        lastError = 'HTTP ${response.statusCode}: $reason';
        if (!shouldTryNextKey(response.statusCode)) {
          throw StateError('Gemini request failed: $lastError');
        }
      } on StateError {
        rethrow;
      } catch (error) {
        lastError = error;
      }
    }
    throw StateError(
      'All ${keys.length} Gemini API key(s) failed. Last error: $lastError',
    );
  }

  static Map<String, dynamic> _findOutputImage(Map<String, dynamic> payload) {
    final direct = payload['output_image'];
    if (direct is Map<String, dynamic>) return direct;
    for (final key in ['outputs', 'output']) {
      final outputs = payload[key];
      if (outputs is List) {
        for (final output in outputs.whereType<Map<String, dynamic>>()) {
          if (output['type'] == 'image') {
            return output;
          }
        }
      }
    }
    throw StateError('Gemini did not return an image.');
  }

  static String mimeTypeForPath(String path) {
    final extension = p.extension(path).replaceFirst('.', '').toLowerCase();
    return switch (extension) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      'webp' => 'image/webp',
      'gif' => 'image/gif',
      'bmp' => 'image/bmp',
      'tif' || 'tiff' => 'image/tiff',
      'heic' => 'image/heic',
      'avif' => 'image/avif',
      'mp4' || 'm4v' => 'video/mp4',
      'mov' => 'video/quicktime',
      'webm' => 'video/webm',
      'mkv' => 'video/x-matroska',
      'avi' => 'video/x-msvideo',
      '3gp' => 'video/3gpp',
      'ogv' => 'video/ogg',
      _ => throw FormatException('Unsupported attachment format: $extension'),
    };
  }

  static const _chatTools = [
    {
      'name': 'generate_image',
      'description': 'Use this when the user asks to create, draw, generate, or edit an image. Their request should be passed as the image prompt. Gallery saves the generated image to the selected media folder.',
      'parameters': {
        'type': 'OBJECT',
        'properties': {
          'prompt': {
            'type': 'STRING',
            'description': 'The complete image-generation prompt based on the user request.',
          },
        },
        'required': ['prompt'],
      },
    },
    {
      'name': 'rename_selected_media',
      'description': 'Propose renaming the media item currently open in Gallery. Do not execute it; the user must confirm.',
      'parameters': {
        'type': 'OBJECT',
        'properties': {
          'new_name': {'type': 'STRING'},
        },
        'required': ['new_name'],
      },
    },
    {
      'name': 'move_selected_media_to_trash',
      'description': 'Propose moving the currently open Gallery media item to the desktop Trash. The user must confirm.',
      'parameters': {'type': 'OBJECT', 'properties': <String, dynamic>{}},
    },
  ];
}
