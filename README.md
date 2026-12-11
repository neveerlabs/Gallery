# Gallery

Gallery is a Linux desktop photo and video library built with Flutter. It helps you browse and manage a local media collection, with optional Gemini-powered analysis, chat, and image creation.

## Features

- Scan and monitor a library folder, then browse photos and videos with search, persistent favorites, and a continuous media grid.
- Create library folders, move selected media between folders or into the Locked Folder, and rename or trash media and folders.
- Review trashed library media and folders, then restore them to their original locations or permanently delete them.
- Select all or clear Trash items with the toolbar or Ctrl/Cmd+A; Trash selection supports only restore and permanent deletion.
- Undo recent reversible actions for the current session with the capsule Undo button or Ctrl/Cmd+Z when a text field is not focused.
- Preview photos and videos full-screen with zoom and playback controls.
- Use a collapsible navigation sidebar, dedicated Trash and Locked Folder views, and an error notification panel.
- Optionally configure Gemini API keys for background media analysis, semantic chat and retrieval, and image generation.
- Keep media, settings, chat history, and analysis data on the local machine. Locked Folder contents are excluded from AI analysis.

## Requirements

- Flutter stable SDK and Dart
- Linux desktop dependencies: GTK 3, Clang, CMake, Ninja, and `pkg-config`
- `gio` for desktop Trash integration
- `ffmpeg` and `ffprobe` for video thumbnails and analysis

## Getting started

```sh
flutter pub get
flutter run -d linux
```

Build a release bundle with `flutter build linux --release`.

Choose a library folder in the app, then use **Add media** to copy files into it. Add Gemini API keys in **Settings** to enable AI features. AI use sends relevant text or media to Google and may incur API charges.

## Local data

- Settings and configured API keys: `$XDG_CONFIG_HOME/gallery/settings.json`, or `$HOME/.config/gallery/settings.json`.
- Chat history and media-analysis results: `$XDG_DATA_HOME/gallery/chat.sqlite3`, or `$HOME/.local/share/gallery/chat.sqlite3`.
- Chat attachments reference the original media paths; Gallery does not copy attached media into the database.

On Linux, the settings file is restricted to the current user. Gallery does not operate a public backend.

## Checks

```sh
dart format --set-exit-if-changed lib test
flutter analyze
flutter test
```
