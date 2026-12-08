# Gallery

Gallery is a Linux-only Flutter desktop application for browsing and managing photos and videos in one local folder. The gallery is the main experience; Gemini chat and image generation are optional.

## Requirements

- Flutter stable SDK and Dart
- Linux desktop build dependencies: GTK 3, Clang, CMake, Ninja, and pkg-config
- `gio` for moving deleted files to the desktop Trash
- `ffmpeg` and `ffprobe` for video thumbnails and background video analysis

## Run

```sh
flutter pub get
flutter run -d linux
```

Build a release desktop bundle with:

```sh
flutter build linux --release
```

## Local media library

Choose one folder as the library. Gallery scans it recursively for common photo and video formats, watches the folder for changes, shows a large media grid, and supports search, favorites, full-screen photo/video preview, rename, and moving files to the desktop Trash. Preview controls fade when idle. Triple-click and drag in any direction to zoom around the click point; zoom resets when released. For videos, playback and elapsed/total duration appear in a timeline at the bottom of the video, with play/pause beside the elapsed time; double-click the left/right half or use Left/Right to seek 5 seconds, and Space toggles playback. Escape closes the preview. **Add media** copies selected files into the library folder.

Gallery stores its folder choice and Gemini API keys in `$XDG_CONFIG_HOME/gallery/settings.json`, or `$HOME/.config/gallery/settings.json` when `XDG_CONFIG_HOME` is unset. On Linux, the settings file is restricted to the current user.

Chat history and media-analysis results are stored locally in the SQLite database `$XDG_DATA_HOME/gallery/chat.sqlite3`, or `$HOME/.local/share/gallery/chat.sqlite3` when `XDG_DATA_HOME` is unset. Message attachment records contain references to the original media paths; Gallery does not copy attached files into the project or database. Semantic embeddings for conversation messages are cached in SQLite, keyed by message content so edited messages are re-indexed.

## Optional Gemini chat and image creation

Add one or more Gemini API keys under **Settings**. Chat uses `gemini-3.5-flash-lite`; semantic retrieval uses `gemini-embedding-001`; image creation/editing uses `gemini-nano-banana-2.1`. Ask for an image in the chat to create it; there is no separate image-generation control. New generated images are saved under `<library-folder>/generate`.

Gallery tries the next configured key after authentication, rate-limit, network, timeout, or server failures. For conversation RAG, Gemini embeddings are created once for each uncached historical message and stored locally; each question is embedded for search, and only up to four relevant messages plus their paired turns are sent as chat context. The first indexing pass sends existing chat text to Google's embedding API; subsequent requests reuse the local vectors. Semantic media retrieval embeds filenames, parent-folder names, detailed visual descriptions, and categorized scene, pose, clothing, expression, and subject tags for up to the 1,000 most recent items; its embedding index is cached locally. Image requests also score overlap between the user's words and those individual tag categories, then use photorealism/quality as a smaller tie-breaker, so a bedroom/smiling/crop-top request can retrieve different images than a forest/dancing/jacket request. Chat prompts and media explicitly attached to a message or opened as context are also sent to Google. For image creation, user-supplied photos are passed first as identity/subject references; up to four photos total can be sent, with remaining slots reserved for relevant retrieved photos rated highly for photorealism and visual quality. Those Gallery examples are sent as actual image data and used only for photographic treatment, not subject identity. Gallery tracks selected style references and slightly down-ranks often reused examples, allowing similarly relevant photos to rotate while keeping the requested scene/pose/clothing as the primary match. The attachment picker presents library media as a thumbnail grid and does not copy the files. In the chat composer, Enter sends and Shift+Enter adds a line break. Gallery does not operate a public backend.

When an API key is configured, background media analysis runs serially after startup and when scans discover new or changed files. Each full photo is sent to Gemini; each video is represented by three cached frames sampled across its duration. Gallery stores the resulting description, subject, detailed reusable visual prompt, composition, lighting, palette, camera perspective, texture details, categorized scene/location, pose/action, visible-clothing, expression and subject tags, suggested filename, photorealism and visual-quality scores, original filename, content signature, and error state locally in SQLite. Tags identify what appears in each asset; they are used to match requested scene/pose/clothing rather than repeatedly selecting by quality score alone. Clothing tags are neutral visible-garment descriptions, not an assessment of attractiveness or an inference about age. AI-suggested filenames are applied automatically, preserving the original extension, avoiding collisions, and updating saved chat attachment paths. Unchanged successful items are not analyzed again; failed items stay cached and can be retried from the failure notification or after the file changes. This release refreshes previous analysis signatures once, so existing items are reanalyzed to populate the new visual fields. Each media-analysis request is limited to 20 MB of combined image data. Because this feature sends visual content to Gemini and uses API quota, it may incur provider charges. The media is used for inference, not model training.

Semantic retrieval now includes locally cached visual descriptions and tags alongside filenames and folder metadata. Photo/video contents are sent only during background analysis, when attached/opened as context, or when used as image-generation references.

AI-proposed rename and Trash operations require user confirmation. Gemini's own service policies and safety controls still apply.

## Checks

```sh
dart format --set-exit-if-changed lib test
flutter analyze
flutter test
flutter build linux --debug
```
