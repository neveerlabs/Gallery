import 'dart:io';

import 'package:path/path.dart' as p;

enum MediaKind { photo, video, generated }

class MediaAsset {
  const MediaAsset({
    required this.path,
    required this.name,
    required this.kind,
    required this.size,
    required this.modifiedAt,
  });

  final String path;
  final String name;
  final MediaKind kind;
  final int size;
  final DateTime modifiedAt;

  String get extension => p.extension(name).replaceFirst('.', '').toLowerCase();
  bool get isPhoto => kind != MediaKind.video;

  static const imageExtensions = {
    'jpg',
    'jpeg',
    'png',
    'webp',
    'gif',
    'bmp',
    'tif',
    'tiff',
    'heic',
    'avif',
  };
  static const videoExtensions = {
    'mp4',
    'mov',
    'm4v',
    'webm',
    'mkv',
    'avi',
    '3gp',
    'ogv',
  };

  static MediaKind? kindForPath(String path) {
    final extension = p.extension(path).replaceFirst('.', '').toLowerCase();
    if (imageExtensions.contains(extension)) return MediaKind.photo;
    if (videoExtensions.contains(extension)) return MediaKind.video;
    return null;
  }

  static Future<MediaAsset> fromFile(File file, {String? root}) async {
    final metadata = await file.stat();
    final kind = kindForPath(file.path);
    if (kind == null) {
      throw FormatException('Unsupported media type: ${file.path}');
    }
    return MediaAsset(
      path: file.path,
      name: p.basename(file.path),
      kind:
          root != null &&
              (p.isWithin(p.join(root, 'generate'), file.path) ||
                  p.isWithin(p.join(root, 'Generated'), file.path))
          ? MediaKind.generated
          : kind,
      size: metadata.size,
      modifiedAt: metadata.modified,
    );
  }
}
