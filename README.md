# Gallery

Gallery is a Linux-only Flutter desktop application for browsing and managing photos and videos in one local folder. The gallery is the main experience; Gemini chat and image generation are optional.

## Requirements

- Flutter stable SDK and Dart
- Linux desktop build dependencies: GTK 3, Clang, CMake, Ninja, and pkg-config
- `gio` for moving deleted files to the desktop Trash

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

Choose one folder as the library. Gallery scans it recursively for common photo and video formats, watches the folder for changes, shows a large media grid, and supports search, favorites, full-size photo viewing, video playback, rename, and moving files to the desktop Trash. **Add media** copies selected files into the library folder.

Gallery stores its folder choice and Gemini API keys in `$XDG_CONFIG_HOME/gallery/settings.json`, or `$HOME/.config/gallery/settings.json` when `XDG_CONFIG_HOME` is unset. On Linux, the settings file is restricted to the current user.

Chat history is stored locally in the SQLite database `$XDG_DATA_HOME/gallery/chat.sqlite3`, or `$HOME/.local/share/gallery/chat.sqlite3` when `XDG_DATA_HOME` is unset. Message attachment records contain references to the original media paths; Gallery does not copy attached files into the project or database. Semantic embeddings for conversation messages are cached in SQLite, keyed by message content so edited messages are re-indexed.

## Optional Gemini chat and image creation

Add one or more Gemini API keys under **Settings**. Chat uses `gemini-3.5-flash-lite`; semantic retrieval uses `gemini-embedding-001`; image creation/editing uses `gemini-nano-banana-2.1`. Ask for an image in the chat to create it; there is no separate image-generation control. Generated images are saved directly under `<library-folder>/Generated`.

Gallery tries the next configured key after authentication, rate-limit, network, timeout, or server failures. For conversation RAG, Gemini embeddings are created once for each uncached historical message and stored locally; each question is embedded for search, and only up to four relevant messages plus their paired turns are sent as chat context. The first indexing pass sends existing chat text to Google's embedding API; subsequent requests reuse the local vectors. Semantic media retrieval sends filenames and parent-folder names (up to the 1,000 most recent items) to Google; its embedding index is cached locally. Chat prompts and media explicitly attached to a message or opened as context are also sent to Google. Image generation can additionally use up to four semantically matched library photos as image references. The attachment picker presents library media as a thumbnail grid and does not copy the files. In the chat composer, Enter sends and Shift+Enter adds a line break. Gallery does not operate a public backend.

Photo and video contents are not automatically uploaded or used to train Gemini. Semantic retrieval searches names and folder metadata, not visual content; photos are sent only when attached, opened as context, or used as references during image generation. Model inference is not model training.

AI-proposed rename and Trash operations require user confirmation. Gemini's own service policies and safety controls still apply.

## Checks

```sh
dart format --set-exit-if-changed lib test
flutter analyze
flutter test
flutter build linux --debug
```
