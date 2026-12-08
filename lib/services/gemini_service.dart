import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../models/media_analysis.dart';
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

  Future<MediaAnalysis> analyzeMedia(MediaAsset asset) async {
    final imagePaths = asset.kind == MediaKind.video
        ? await _library.videoAnalysisFrames(asset)
        : [asset.path];
    final sampleDescription = asset.kind == MediaKind.video
        ? 'these ${imagePaths.length} sampled frames in chronological order from one video'
        : 'this full photo';
    final analysisInstructions = [
      'Visually inspect $sampleDescription and create detailed factual metadata for a media library and future photorealistic image prompting. ',
      'Return only JSON with keys: "description" (one-sentence summary), "subject" (main visible subjects and observable attributes only), ',
      '"visual_prompt" (a reusable detailed description of the visible scene and photographic treatment, including the actual subject, framing, composition, lighting, palette, perspective, and textures; do not invent objects), ',
      '"composition" (framing, subject placement, foreground/background, depth), ',
      '"lighting" (direction, softness, contrast, time-of-day appearance only when evident), ',
      '"color_palette" (dominant colors and tonal contrast), ',
      '"camera_perspective" (visible angle, distance, depth-of-field or lens impression only when evident), ',
      '"texture_details" (visible material, skin, fabric, environment and fine detail), ',
      '"scene_tags" (specific visible setting/environment tags such as bedroom, kitchen, forest, beach, city street, studio, indoors, or outdoors; only what is visible), ',
      '"pose_tags" (observable posture and action such as sitting, standing, lying down, walking, dancing, looking at camera, or hand near face), ',
      '"clothing_tags" (neutral, literal visible garment and coverage tags such as t-shirt, crop top, dress, jacket, swimwear, or sleeveless; do not infer age or sexualize the subject), ',
      '"expression_tags" (visible expression such as smiling, neutral, surprised, or frowning), ',
      '"subject_tags" (visible subject count/type and non-sensitive appearance details useful for matching, such as person, long dark hair, glasses, or close-up portrait; do not identify people or infer ethnicity), ',
      '"suggested_filename" (descriptive 2-6 word lowercase ASCII filename stem using hyphens, no extension), ',
      '"tags" (3-8 concise visual or photographic tags; add photorealistic/reference-worthy only when supported by the actual pixels), ',
      '"photorealism_score" (0-1, how convincingly this source itself looks like a real photograph), ',
      '"visual_quality_score" (0-1, technical clarity, composition, lighting and usefulness as a reference), and "confidence" (0-1). ',
      'Scores must reflect what is visible, not the subject\'s attractiveness. Do not guess identity, exact location, date, ethnicity, or details not clearly visible. ',
      'Keep each text field concise but specific.',
    ].join();
    final parts = <Map<String, dynamic>>[
      {'text': analysisInstructions},
    ];
    var totalBytes = 0;
    for (final imagePath in imagePaths) {
      final image = await _inlineMedia(
        imagePath,
        maxBytes: 20 * 1024 * 1024 - totalBytes,
      );
      totalBytes += image.$2;
      parts.add(image.$1);
    }
    final response = await _request('models/$chatModel:generateContent', {
      'contents': [
        {'role': 'user', 'parts': parts},
      ],
      'generationConfig': {'responseMimeType': 'application/json'},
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
    final text = responseParts is List
        ? responseParts
              .whereType<Map<String, dynamic>>()
              .map((part) => part['text'])
              .whereType<String>()
              .join()
              .trim()
        : '';
    if (text.isEmpty) {
      throw StateError('Gemini returned no media analysis for ${asset.name}.');
    }
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic> ||
        decoded['description'] is! String ||
        decoded['subject'] is! String ||
        decoded['visual_prompt'] is! String ||
        decoded['composition'] is! String ||
        decoded['lighting'] is! String ||
        decoded['color_palette'] is! String ||
        decoded['camera_perspective'] is! String ||
        decoded['texture_details'] is! String ||
        decoded['scene_tags'] is! List ||
        decoded['pose_tags'] is! List ||
        decoded['clothing_tags'] is! List ||
        decoded['expression_tags'] is! List ||
        decoded['subject_tags'] is! List ||
        decoded['suggested_filename'] is! String ||
        decoded['tags'] is! List ||
        decoded['photorealism_score'] is! num ||
        decoded['visual_quality_score'] is! num ||
        decoded['confidence'] is! num) {
      throw FormatException(
        'Gemini returned invalid media analysis for ${asset.name}.',
      );
    }
    final description = (decoded['description'] as String).trim();
    final subject = (decoded['subject'] as String).trim();
    final visualPrompt = (decoded['visual_prompt'] as String).trim();
    final composition = (decoded['composition'] as String).trim();
    final lighting = (decoded['lighting'] as String).trim();
    final colorPalette = (decoded['color_palette'] as String).trim();
    final cameraPerspective = (decoded['camera_perspective'] as String).trim();
    final textureDetails = (decoded['texture_details'] as String).trim();
    List<String> tagsFor(String key) => (decoded[key] as List)
        .whereType<String>()
        .map((tag) => tag.trim())
        .where((tag) => tag.isNotEmpty && tag.length <= 64)
        .take(12)
        .toList(growable: false);
    final sceneTags = tagsFor('scene_tags');
    final poseTags = tagsFor('pose_tags');
    final clothingTags = tagsFor('clothing_tags');
    final expressionTags = tagsFor('expression_tags');
    final subjectTags = tagsFor('subject_tags');
    final suggestedName = (decoded['suggested_filename'] as String).trim();
    final tags = (decoded['tags'] as List)
        .whereType<String>()
        .map((tag) => tag.trim())
        .where((tag) => tag.isNotEmpty && tag.length <= 64)
        .take(8)
        .toList(growable: false);
    final confidence = (decoded['confidence'] as num).toDouble();
    final photorealismScore = (decoded['photorealism_score'] as num).toDouble();
    final visualQualityScore = (decoded['visual_quality_score'] as num)
        .toDouble();
    if (description.isEmpty ||
        description.length > 500 ||
        subject.length > 500 ||
        visualPrompt.isEmpty ||
        visualPrompt.length > 2000 ||
        composition.length > 500 ||
        lighting.length > 500 ||
        colorPalette.length > 500 ||
        cameraPerspective.length > 500 ||
        textureDetails.length > 500 ||
        suggestedName.isEmpty ||
        suggestedName.length > 120 ||
        tags.isEmpty ||
        !photorealismScore.isFinite ||
        photorealismScore < 0 ||
        photorealismScore > 1 ||
        !visualQualityScore.isFinite ||
        visualQualityScore < 0 ||
        visualQualityScore > 1 ||
        !confidence.isFinite ||
        confidence < 0 ||
        confidence > 1) {
      throw FormatException(
        'Gemini returned incomplete media analysis for ${asset.name}.',
      );
    }
    return MediaAnalysis(
      path: asset.path,
      originalName: asset.name,
      signature: mediaSignature(asset),
      description: description,
      subject: subject,
      visualPrompt: visualPrompt,
      composition: composition,
      lighting: lighting,
      colorPalette: colorPalette,
      cameraPerspective: cameraPerspective,
      textureDetails: textureDetails,
      sceneTags: sceneTags,
      poseTags: poseTags,
      clothingTags: clothingTags,
      expressionTags: expressionTags,
      subjectTags: subjectTags,
      suggestedName: suggestedName,
      tags: tags,
      confidence: confidence,
      photorealismScore: photorealismScore,
      visualQualityScore: visualQualityScore,
      error: null,
      analyzedAt: DateTime.now().toUtc().toIso8601String(),
    );
  }

  Future<List<MediaAsset>> retrieveRelevantAssets(
    String query,
    List<MediaAsset> assets, {
    bool preferPhotorealisticReferences = false,
  }) async {
    final candidates = assets.take(1000).toList(growable: false);
    if (query.trim().isEmpty || candidates.isEmpty) return const [];

    final index = await _library.readSemanticIndex();
    final analyses = await chatStore?.loadMediaAnalyses() ?? const {};
    final usage = preferPhotorealisticReferences
        ? await chatStore?.loadMediaReferenceUsage() ?? const {}
        : const <String, int>{};
    final activeIndex = <String, dynamic>{};
    final missing = <MediaAsset>[];
    for (final asset in candidates) {
      final signature =
          '${mediaSignature(asset)}:${asset.name}:${mediaAnalysisHash(analyses[asset.path])}';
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
                            'title: ${asset.name} | text: ${p.basename(p.dirname(asset.path))} ${asset.kind.name} ${mediaAnalysisDocument(analyses[asset.path])}',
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
              '${mediaSignature(asset)}:${asset.name}:${mediaAnalysisHash(analyses[asset.path])}',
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
        final suitability = referenceSuitability(analyses[asset.path]);
        final reusePenalty = math.min(0.15, (usage[asset.path] ?? 0) * 0.025);
        ranked.add((
          asset: asset,
          score:
              score +
              mediaTagRelevance(analyses[asset.path], query) +
              (preferPhotorealisticReferences ? suitability * 0.2 : 0) -
              reusePenalty,
        ));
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
      final analyses = await chatStore?.loadMediaAnalyses() ?? const {};
      final ragContext = ragAssets
          .take(12)
          .map(
            (asset) =>
                '${asset.name}|${asset.kind.name}|${root == null ? asset.name : p.relative(asset.path, from: root)}|${asset.size} bytes|${mediaAnalysisDocument(analyses[asset.path])}',
          )
          .join('\n');
      parts.insert(0, {
        'text':
            'Relevant Gallery items retrieved by semantic search over filenames, parent-folder names, and cached visual descriptions/tags when available:\n$ragContext\nUse these paths and analysis metadata as local retrieval context.',
      });
    }
    if (totalBytes > 20 * 1024 * 1024) {
      throw const FormatException(
        'Attachments exceed the 20 MB combined limit.',
      );
    }
    contents.add({'role': 'user', 'parts': parts});
    final response = await _request('models/$chatModel:generateContent', {
      'systemInstruction': {
        'parts': [
          {
            'text': 'You are the Gallery assistant. Understand the user’s actual image request before writing an image prompt: identify the requested subject, action, setting, composition, mood, and constraints, and do not add conflicting details. Unless another style is requested, aim for convincing photorealism. Inspect any user-supplied image attachments visually. If the user asks to depict the same person or subject, treat those attachments as identity/subject references and preserve their visible facial geometry, distinctive features, skin tone, hairstyle, and body proportions as faithfully as the image model permits; do not guess identity or alter these traits for beautification. Treat Gallery library photos retrieved as examples only for photorealism, lighting, composition, and image quality; do not copy their people or subject identity unless the user specifically asks. Use the generate_image tool for image creation and provide a clear, detailed prompt grounded in the actual user request and visual references.',
          },
        ],
      },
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
        final userReferences = <String>{
          if (selectedAsset?.isPhoto ?? false) selectedAsset!.path,
          ...attachmentPaths.where(
            (path) => MediaAsset.kindForPath(path) == MediaKind.photo,
          ),
        }.take(4).toList(growable: false);
        final analyses = await chatStore?.loadMediaAnalyses() ?? const {};
        final styleReferenceLimit = 4 - userReferences.length;
        final styleReferences = ragAssets
            .where(
              (asset) =>
                  asset.isPhoto &&
                  !userReferences.contains(asset.path) &&
                  isStrongPhotorealisticReference(analyses[asset.path]),
            )
            .take(styleReferenceLimit)
            .map((asset) => asset.path)
            .toList(growable: false);
        await chatStore?.recordMediaReferencesUsed(styleReferences);
        final generated = await generateImage(
          imagePrompt,
          root,
          userRequest: prompt,
          userReferencePaths: userReferences,
          styleReferencePaths: styleReferences,
        );
        return ChatReply(
          text: 'Image created and saved to ${p.basename(root)}/generate.',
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
    String root, {
    required String userRequest,
    required List<String> userReferencePaths,
    required List<String> styleReferencePaths,
  }) async {
    final input = <Map<String, dynamic>>[
      {
        'type': 'text',
        'text':
            'USER REQUEST:\n$userRequest\n\nIMAGE PROMPT:\n$prompt\n\nDefault to convincing photorealism with natural anatomy, authentic skin and material texture, plausible light, and realistic camera perspective unless the user requests another style. The next ${userReferencePaths.length} image(s), in order, are supplied by the user. If the request asks to use the person or subject shown, use these as the primary identity/subject references and preserve visible traits faithfully without beautification. The following ${styleReferencePaths.length} image(s), in order, are Gallery photographs selected for strong photorealism and visual quality; inspect their actual pixels and use only their photographic treatment (composition, lighting, color, perspective, and detail), never their subject identity. Do not invent details that conflict with the user request.',
      },
    ];
    final referencePaths = [...userReferencePaths, ...styleReferencePaths];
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
    final directory = Directory(p.join(root, 'generate'));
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
      'description': 'Use this when the user asks to create, draw, generate, or edit an image. Analyze their full request and visually inspect supplied user images before constructing a detailed, realistic image prompt that preserves the depicted subject faithfully when requested. Use retrieved Gallery photographs only as separate photorealism and image-quality references. Gallery saves the output inside the selected media folder under generate/.',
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
