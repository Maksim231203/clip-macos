# Contributing to Clip

Open an issue for a reproducible bug or a focused improvement. Include your macOS version, hardware architecture and steps to reproduce. Use sample text and files created for the report. Keep clipboard contents, private paths and credentials out of issues and screenshots.

Use Swift 6 and the macOS 26 SDK. Run `./scripts/test.sh` and `./scripts/build-app.sh` from the repository root. Tests use named pasteboards and temporary history directories. UI changes should be checked in both languages and with Reduce Motion enabled.

The project targets macOS 15. Use availability checks around macOS 26 APIs. Keep new capture logic local and preserve the behavior of pinned items and privacy markers.
