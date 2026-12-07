# Changelog

## 1.0.2 · 2026-12-07

- Changed the default circular shortcut to ⌃⌥V and migrated the previous standard binding. The status icon opens the circular menu on right-click or Control-click.
- Recheck focus for up to 500 ms before pasting. Verify the same application, window and editable field without requiring the same selection range.
- Show a copy-only notice when automatic paste is unavailable, including a link to Accessibility settings when permission is missing.
- Log shortcut, window and paste stages locally without storing clipboard contents.

## 1.0.1 · 2026-12-07

- Added an explicit menu bar command to open the circular menu. Global shortcuts now report registration conflicts and try a fallback for the default circular shortcut.
- Use screen coordinates for outside clicks on both panels, including events without an AppKit window.
- Insert with one click or Enter into the verified original editable field. Copy to the clipboard when Accessibility access or a reliable destination is unavailable.
- Keep the panel open when pinning or deleting entries.

## 1.0.0 · 2026-12-07

- Added local clipboard history for plain text, code, links, images and file references.
- Added a searchable floating history panel and a circular action menu.
- Added configurable shortcuts, Accessibility-based paste, capture exclusions and launch at login.
- Added English and Russian interfaces, app icons and a macOS build workflow.
