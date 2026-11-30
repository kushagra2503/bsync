# Changelog

## 1.0.0

First release.

- Syncs every external screen with the MacBook's built-in brightness: brightness keys, Control Center and auto-brightness.
- DDC/CI control for monitors on Apple Silicon, DisplayServices for Apple displays.
- Software dimming for TVs and screens without DDC/CI, chosen automatically.
- Per-screen `--min` / `--max` ranges, `--disable`, and `--method auto|ddc|software`.
- Background service that starts at login (`bsync start` / `bsync stop`), with hot-plug and wake handling.
