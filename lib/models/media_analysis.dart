import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'media_asset.dart';

class MediaAnalysis {
  const MediaAnalysis({
    required this.path,
    required this.originalName,
    required this.signature,
    required this.description,
    this.subject,
    this.visualPrompt,
    this.composition,
    this.lighting,
    this.colorPalette,
    this.cameraPerspective,
    this.textureDetails,
    this.sceneTags = const [],
    this.poseTags = const [],
    this.clothingTags = const [],
    this.expressionTags = const [],
    this.subjectTags = const [],
    required this.suggestedName,
    required this.tags,
    required this.confidence,
    this.photorealismScore,
    this.visualQualityScore,
    required this.error,
    required this.analyzedAt,
  });

  final String path;
  final String originalName;
  final String signature;
  final String? description;
  final String? subject;
  final String? visualPrompt;
  final String? composition;
  final String? lighting;
  final String? colorPalette;
  final String? cameraPerspective;
  final String? textureDetails;
  final List<String> sceneTags;
  final List<String> poseTags;
  final List<String> clothingTags;
  final List<String> expressionTags;
  final List<String> subjectTags;
  final String? suggestedName;
  final List<String> tags;
  final double? confidence;
  final double? photorealismScore;
  final double? visualQualityScore;
  final String? error;
  final String analyzedAt;

  bool get succeeded => error == null;

  factory MediaAnalysis.fromRow(Map<String, Object?> row) => MediaAnalysis(
    path: row['path']! as String,
    originalName:
        row['original_name'] as String? ?? p.basename(row['path']! as String),
    signature: row['signature']! as String,
    description: row['description'] as String?,
    subject: row['subject'] as String?,
    visualPrompt: row['visual_prompt'] as String?,
    composition: row['composition'] as String?,
    lighting: row['lighting'] as String?,
    colorPalette: row['color_palette'] as String?,
    cameraPerspective: row['camera_perspective'] as String?,
    textureDetails: row['texture_details'] as String?,
    sceneTags: _decodeTags(row['scene_tags_json']),
    poseTags: _decodeTags(row['pose_tags_json']),
    clothingTags: _decodeTags(row['clothing_tags_json']),
    expressionTags: _decodeTags(row['expression_tags_json']),
    subjectTags: _decodeTags(row['subject_tags_json']),
    suggestedName: row['suggested_name'] as String?,
    tags: (jsonDecode(row['tags_json']! as String) as List)
        .whereType<String>()
        .toList(growable: false),
    confidence: (row['confidence'] as num?)?.toDouble(),
    photorealismScore: (row['photorealism_score'] as num?)?.toDouble(),
    visualQualityScore: (row['visual_quality_score'] as num?)?.toDouble(),
    error: row['error'] as String?,
    analyzedAt: row['analyzed_at']! as String,
  );
}

String mediaSignature(MediaAsset asset) =>
    '4:${asset.modifiedAt.microsecondsSinceEpoch}:${asset.size}';

String mediaAnalysisDocument(MediaAnalysis? analysis) {
  if (analysis == null || !analysis.succeeded) return '';
  return [
    if (analysis.description?.isNotEmpty ?? false)
      'description: ${analysis.description}',
    if (analysis.subject?.isNotEmpty ?? false) 'subject: ${analysis.subject}',
    if (analysis.visualPrompt?.isNotEmpty ?? false)
      'photorealistic visual prompt: ${analysis.visualPrompt}',
    if (analysis.composition?.isNotEmpty ?? false)
      'composition: ${analysis.composition}',
    if (analysis.lighting?.isNotEmpty ?? false)
      'lighting: ${analysis.lighting}',
    if (analysis.colorPalette?.isNotEmpty ?? false)
      'color palette: ${analysis.colorPalette}',
    if (analysis.cameraPerspective?.isNotEmpty ?? false)
      'camera perspective: ${analysis.cameraPerspective}',
    if (analysis.textureDetails?.isNotEmpty ?? false)
      'texture and detail: ${analysis.textureDetails}',
    if (analysis.sceneTags.isNotEmpty)
      'scene/location tags: ${analysis.sceneTags.join(', ')}',
    if (analysis.poseTags.isNotEmpty)
      'pose/action tags: ${analysis.poseTags.join(', ')}',
    if (analysis.clothingTags.isNotEmpty)
      'visible clothing tags: ${analysis.clothingTags.join(', ')}',
    if (analysis.expressionTags.isNotEmpty)
      'expression tags: ${analysis.expressionTags.join(', ')}',
    if (analysis.subjectTags.isNotEmpty)
      'visible subject tags: ${analysis.subjectTags.join(', ')}',
    if (analysis.tags.isNotEmpty) 'tags: ${analysis.tags.join(', ')}',
    if (analysis.photorealismScore != null)
      'photorealism score: ${analysis.photorealismScore}',
    if (analysis.visualQualityScore != null)
      'visual quality score: ${analysis.visualQualityScore}',
  ].join(' | ');
}

bool isStrongPhotorealisticReference(MediaAnalysis? analysis) =>
    analysis != null &&
    analysis.succeeded &&
    (analysis.photorealismScore ?? 0) >= 0.75 &&
    (analysis.visualQualityScore ?? 0) >= 0.7;

double referenceSuitability(MediaAnalysis? analysis) {
  if (!isStrongPhotorealisticReference(analysis)) return 0;
  return ((analysis!.photorealismScore! + analysis.visualQualityScore!) / 2);
}

double mediaTagRelevance(MediaAnalysis? analysis, String query) {
  if (analysis == null || !analysis.succeeded || query.trim().isEmpty) {
    return 0;
  }
  final queryWords = _tagWords(query);
  if (queryWords.isEmpty) return 0;
  final categories = <({List<String> tags, double weight})>[
    (tags: analysis.sceneTags, weight: 0.1),
    (tags: analysis.poseTags, weight: 0.1),
    (tags: analysis.clothingTags, weight: 0.1),
    (tags: analysis.expressionTags, weight: 0.08),
    (tags: analysis.subjectTags, weight: 0.08),
  ];
  var score = 0.0;
  for (final category in categories) {
    var match = 0.0;
    for (final tag in category.tags) {
      final words = _tagWords(tag);
      if (words.isEmpty) continue;
      final overlap = words.intersection(queryWords).length / words.length;
      if (overlap > match) match = overlap;
    }
    score += category.weight * match;
  }
  return score;
}

Set<String> _tagWords(String value) => value
    .toLowerCase()
    .split(RegExp(r'[^a-z0-9]+'))
    .where((word) => word.length > 1)
    .toSet();

String mediaAnalysisHash(MediaAnalysis? analysis) =>
    sha256.convert(utf8.encode(mediaAnalysisDocument(analysis))).toString();

List<String> _decodeTags(Object? value) {
  if (value is! String) return const [];
  final decoded = jsonDecode(value);
  if (decoded is! List) return const [];
  return decoded.whereType<String>().toList(growable: false);
}
