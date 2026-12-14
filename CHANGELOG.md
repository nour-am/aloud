# Changelog

All notable changes to Aloud. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and versions follow [Semantic Versioning](https://semver.org).

## [Unreleased]

## [0.1.1] - 2026-12-14

### Fixed

- "Play in background" could leave the Kindle stuck on Aloud's page until a forced
  restart (reported on a Paperwhite 12th gen, [#2](https://github.com/nour-am/aloud/issues/2)).
  The launcher now confirms the hand-off; without a confirmation Aloud returns to the
  player after 3 seconds and says so, instead of freezing.
- Background playback now also works when Aloud is started by something that blocks or
  ignores the signals the hand-off uses: the launcher resets them before it starts.
- The remaining time, volume and other gray labels could go blank while playing. They
  are now refreshed with a waveform that can draw gray.

### Changed

- A message that is already on screen no longer causes a full repaint every second.

## [0.1.0] - 2026-11-15

First public release.

### Added

- Standalone audiobook player for jailbroken Kindles on FW 5.x, launched from the Kindle
  library or KUAL.
- Single-file books with embedded chapters (`.m4b`, `.m4a`, `.mp3`, `.ogg`, `.opus`,
  `.flac`) and multi-file chapter folders with natural sorting.
- Bluetooth output through the firmware's `mixersink`; headphone jack and speaker on the
  Kindle Touch.
- Play in background while reading, with KUAL controls and a KOReader plugin.
- Pitch-preserving speed (0.75×–3×), sleep timer with fade-out and end-of-chapter mode.
- Atomic position saves with backup recovery; 2-second rewind on resume.
- Low-memory M4B reader (4.7 MB peak on an 8.6-hour book).
- Latin, Greek and Cyrillic text built in; optional Arabic (right-to-left shaping) and
  Chinese/Japanese font packs.
- On-device diagnostics, audio test and performance measurement from KUAL.

[Unreleased]: https://github.com/nour-am/aloud/compare/v0.1.1...HEAD
[0.1.1]: https://github.com/nour-am/aloud/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/nour-am/aloud/releases/tag/v0.1.0
