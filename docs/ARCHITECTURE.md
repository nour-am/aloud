# Aloud — Architecture & decisions

Each decision lists the alternatives considered so a later contributor can revisit it with
the same information. Facts about the Kindle platform (with sources) live in
[RESEARCH.md](RESEARCH.md); this file only records what we decided and why.

## D1. Native C11 binary, no runtime

**Decision:** one C11 program (`aloud`), launched from a shell script by KUAL.

**Why:** lowest CPU, memory and startup cost on 256–512 MB, 1 GHz single/dual-core
Kindles; no interpreter to ship; direct access to the framebuffer, evdev and ALSA.

**Rejected:** KOReader plugin (not standalone — a project requirement); GTK2 app on the stock
X server (less control over e-ink refresh = more refreshes, and depends on firmware libs);
HTML "illusion"/WAF app (no reliable audio API in the Kindle browser engine).

## D2. Fully static ARMv7 musl binary, built with Zig from macOS

**Decision:** compile everything (app + FFmpeg + FBInk + sonic + stb) into one static
executable with `zig cc -target arm-linux-musleabihf -mcpu=cortex_a8`
(wrapper: `tools/arm-cc`).

**Why:**
- Kindle firmware ≥ 5.16.3 switched userland to hard-float (armhf); older firmware is
  soft-float (armel) — see RESEARCH.md. A *static* binary carries its own libc and float
  calling convention, so **one binary runs on both** and on every glibc version. This
  removes an entire class of "works on my Kindle, not yours" failures.
- Cortex-A8 tuning (ARMv7-A, VFPv3-D32, NEON) is the common baseline of every
  audio-capable Kindle we target (i.MX50/6/7 Cortex-A8/A9/A7, MediaTek Cortex-A7/A53 in
  32-bit mode).
- Zig ships the cross linker and musl, so no Docker/crosstool-ng is needed on the dev Mac
  (none is installed). Verified: FFmpeg 9.0.2 cross-builds with NEON+VFP enabled, and a
  static ARM test binary linking all decoders is 1.6 MB stripped.

**Gotcha:** zig parses `-mcpu=cortex-a8` as CPU `cortex` minus feature `a8`. The wrapper
drops any `-mcpu/-march/-mtune/-mfpu/-mfloat-abi` passed by third-party build systems and
pins `-mcpu=cortex_a8` itself.

**Constraint this creates:** a static musl binary **cannot dlopen the device's glibc
libraries** (e.g. `libasound.so.2` with its plugins, `liblipc.so`). Anything we need from
the firmware must be reached through the kernel (ioctl), a socket/D-Bus protocol, or by
spawning a firmware binary (`lipc-set-prop`, `lipc-wait-event`, …). Bluetooth audio does
require a firmware library (GStreamer `mixersink`), so D6 adds one tiny dynamically linked
helper, built twice (zig `arm-linux-gnueabi.2.12` and `arm-linux-gnueabihf.2.20`, both
verified to compile), that receives PCM over a pipe.

## D3. Audio decoding: minimal static FFmpeg (LGPL parts only)

**Decision:** FFmpeg 9.0.2 built by `scripts/build-ffmpeg.sh` with `--disable-everything`
and only: demuxers mov, mp3, ogg, flac, wav, aac, matroska; decoders aac, mp3float, mp3,
opus, vorbis, flac, alac, pcm_*; parsers aac, mpegaudio, flac, opus, vorbis; protocol file;
libswresample. No video, filters, network, autodetected externals or GPL components.

**Why:** battle-tested handling of real-world files (VBR MP3 seeking, broken M4B atoms,
both M4B chapter flavours, ID3 CHAP, Opus/Vorbis), accurate seeking, chapters and tags
for free, NEON-optimised decoders. Decode cost for speech AAC/MP3 is ~1–3 % of one core.

**Rejected:** minimp3 + faad2 + hand-written MP4 parser (smaller, but every malformed file
in the wild becomes our bug); device GStreamer (plugin set differs per firmware).

## D4. Speed control: sonic

**Decision:** [sonic](https://github.com/waywardgeek/sonic) (Apache-2.0, single C file) for
pitch-preserving 0.5–3.0× playback, applied after resampling to the output format.

**Why:** designed for speech, far cheaper than FFmpeg's `atempo` (which would also pull in
libavfilter). Also provides volume scaling if we need software volume.

## D5. Display: own 8-bit canvas, FBInk for the e-ink plumbing

**Decision:**
- UI is drawn into an in-memory 8-bit grayscale canvas by our own small renderer
  (rects, hairlines, rounded rects, anti-aliased vector icons, text).
- Text via `stb_truetype` with a glyph cache; icons are vector paths rasterised with
  `stbtt_Rasterize` (stb's AA scanline rasteriser), so no icon font or image assets.
- Covers decoded with `stb_image` (JPEG/PNG), downscaled with a box filter and
  Floyd–Steinberg-dithered to the 16-level e-ink palette; thumbnails cached on disk.
- Dirty rectangles are pushed to the framebuffer through FBInk and refreshed with an
  explicit waveform per DESIGN.md's refresh policy.
- FBInk is compiled into the binary from source with
  `-DFBINK_FOR_KINDLE -DFBINK_MINIMAL -DFBINK_WITH_INPUT` (+ `-DFBINK_WITH_IMAGE` if we use
  `fbink_print_raw_data` for the blit). Verified to compile with `tools/arm-cc`. Its
  Makefile is not used (gcc-ar defaults, i2c-tools dependency).
- Covers are dithered in software: hardware dithering is broken on PW5/KT per KOReader.
- Waveforms: DU for tiny B/W changes, GL16 for gray partials, GC16 flashing for full
  repaints. Avoid REAGL non-flashing on Kindle (driver expects REAGL to flash). On MTK,
  check whether fast mode must be toggled to stop the driver promoting refreshes to REAGL.

**Why:** FBInk (GPL-3.0-or-later, by NiLuJe, used by KOReader/KFMon) already handles
every Kindle EPDC generation (i.MX `mxcfb`, MediaTek `hwtcon`), device identification,
DPI, inverted/8/32 bpp framebuffers and touch-axis quirks. Owning the canvas keeps the UI
pixel-identical between the Kindle and the host simulator (so screenshots in tests are
exactly what the device shows) and lets us refresh precise regions.

**Licence consequence:** FBInk is GPL-3.0-or-later → Aloud is **GPL-3.0-or-later**
(LICENSE). FFmpeg (LGPL-2.1+), sonic (Apache-2.0) and stb (public domain/MIT) are
compatible. Bundled fonts must be OFL.

## D6. Audio output: PCM pipe into the firmware's GStreamer `mixersink`

**Facts driving this (RESEARCH.md §6):** Bluetooth Kindles have **no ALSA sound card**.
The only working route to Bluetooth A2DP is Lab126's proprietary GStreamer element
`mixersink` (GStreamer 0.10 before FW 5.19, 1.0 from 5.19). Every confirmed recipe feeds it
**S16LE, 44 100 Hz, stereo**. The Kindle Touch instead has a plain ALSA hardware card.

**Decision — two backends behind `audio_out.h`, chosen at runtime:**

1. **`gst` backend (all Bluetooth Kindles).** The static app spawns a tiny helper,
   `aloud-sink`, and writes PCM to its stdin (a pipe; no FIFO on vfat). The helper is the
   *only* dynamically linked code in the project: plain C, ~200 lines, it
   `dlopen()`s `libgstreamer-1.0.so.0` or `libgstreamer-0.10.so.0` (whichever exists),
   builds `fdsrc fd=0 ! <caps> ! mixersink` with the matching caps string (see
   RESEARCH.md §6.3), and accepts PLAY/PAUSE/STOP + position queries on a control pipe.
   It is built twice with Zig — `arm-linux-gnueabi.2.12` (armel, FW < 5.16.3) and
   `arm-linux-gnueabihf.2.20` (armhf) — no GStreamer headers or libs needed at build
   time (we declare the dozen function pointers we use). The launcher picks the build by
   checking `/lib/ld-linux-armhf.so.3` (KOReader's test).
   - Fallback if the helper can't start: spawn the firmware's own `gst-launch-1.0` /
     `gst-launch-0.10` CLI with the same pipeline, if present.
   - Why a helper instead of making the whole app dynamic: keeps FFmpeg, FBInk and all our
     logic in one static binary immune to glibc/float-ABI differences; only the
     GStreamer handshake depends on firmware libraries.
   - Why `fdsrc` over KinAMP's `filesrc` on a FIFO: no filesystem object to clean up after
     a crash. (If `fdsrc` misbehaves with `mixersink` on device, switch to a FIFO in
     `/tmp` exactly like KinAMP.)
2. **`alsa` backend (Kindle Touch, any device with `/proc/asound/cards` listing a card).**
   Raw kernel ALSA (`/dev/snd/pcmC0D0p` ioctls, tinyalsa-style) from the static binary —
   no libasound needed.

**Output format:** always resample to S16LE 44.1 kHz stereo (libswresample), then sonic
(speed), then software volume. Mono sources are duplicated to both channels.

**Behaviour rules:**
- Pause = PAUSE the helper's pipeline (instant, no latency); after 2 min paused, stop the
  helper entirely so the mixer/Bluetooth path can idle. Resume rewinds 2 s (standard
  audiobook behaviour, also absorbs pipe-latency position error).
- Position comes from the helper's pipeline clock when available, else from
  bytes-written minus a measured pipe+sink latency.
- **Volume is software** (no mixer on BT models); the UI says the system level is set in
  Settings › Accessibility › VoiceView › Volume.
- If no Bluetooth device is connected (`lipc-get-prop com.lab126.btfd BTstate` /
  `ListConnected`), show "Connect headphones in Settings › Bluetooth" and don't start
  the pipeline. After a pause longer than ~20 min, BT may have idle-disconnected: try
  `lipc-set-prop com.lab126.btfd Connect <last MAC>` once before showing the message.
  Do **not** cycle `BTenable` (drops headphones for seconds) unless the user asks.

## D12. Power while playing: let the screensaver happen, defer only the suspend

Holding `preventScreenSaver 1` (what KinAMP/LARK do) keeps the device fully awake with the
frontlight on and reportedly swallows short power-button presses. Aloud instead:
- While **playing**: do nothing until powerd emits `readyToSuspend`, then answer with
  `lipc-set-prop com.lab126.powerd deferSuspend <seconds>` (only valid in that state),
  sized to the sleep timer or a long default; re-arm on every `readyToSuspend`.
- While **paused** (or when the sleep timer fires): don't defer, so the Kindle suspends
  normally and the battery is spared.
- Power events are read from a long-lived child `lipc-wait-event -m -s 0
  com.lab126.powerd goingToScreenSaver,outOfScreenSaver,exitingScreenSaver,readyToSuspend,wakeupFromSuspend,suspending`
  whose stdout is one of the main loop's poll fds.
- `goingToScreenSaver` → stop all drawing; `outOfScreenSaver` → one full GC16 repaint.
- **Unverified on current firmware** (RESEARCH.md §6 Unknown #3, #7). If deferSuspend
  doesn't hold audio on some model, the fallback is `preventScreenSaver 1` while playing
  plus our own "screen off" (frontlight to 0 and a static now-playing screen), restored on
  any touch. This is the first thing to test on hardware.

**On-device result (2026-11-03):** `PAUSED` did *not* stop the buffered audio (pause still
~5 s), so pause now ends the stream like a seek does: our PCM fd is `dup2`'d to
`/dev/null` (helper gets EOF, can't block in `NULL`), `STOP` is sent, and resume starts a
fresh helper (it rewinds 2 s anyway). Helpers must run from `/mnt/us`: a `/var/tmp` copy
died at start-up on the test Kindle. If the helper dies at start-up, its exit status is
logged and Aloud retries with firmware `gst-launch` for the session. (The `New clock:
GstSystemClock` lines in `aloud.log` come from the firmware GStreamer, not a fallback.)

**Pause, seek and latency (2026-11-03).** `mixersink` hands PCM to the
Lab126 mixer daemon, which buffers seconds of audio beyond anything Aloud controls, so
draining our FIFO alone left a ~5 s pause delay. Pause therefore sets the helper's
pipeline to `PAUSED` (PLAYING↔PAUSED never needs filesrc's stream lock; this is how
KinAMP pauses). Buffered audio cannot be dropped in place, so a seek (including the 2 s
rewind on resume) silences the old helper and the audio thread starts a fresh one on its
next write; the old one gets EOF and `STOP`, pauses and goes to `NULL`, with a 1 s
`alarm()` as backstop, and is reaped without blocking. The sink delay used for the
on-screen and saved position is measured (`written − POS`, once a second) and logged
once per helper start in `aloud.log`; if POS is unusable it falls back to FIFO bytes +
queue estimate.

## D7. Threads and event loop

- **Main thread:** `poll()` on the touch/button evdev fds, a self-pipe for audio-thread
  notifications, and a single timer for the next UI tick (minute tick, sleep timer,
  autosave). When paused and idle, `poll()` has **no timeout** → zero wakeups.
- **Audio thread:** demux → decode → resample → sonic → blocking write to the output.
  Commands (play, pause, seek, set speed, load book) arrive through a mutex-protected
  command slot + condition variable; it reports position/state back through the self-pipe.
- Position = frames handed to the output minus the output's reported delay, converted to
  book time (accounting for speed).

## D8. Persistence — never lose the position

- State dir: `/mnt/us/extensions/aloud/state/` (inside the extension so uninstall cleans
  up; the zip doesn't contain it so updates keep it).
- `positions.tsv`: one line per book: `key  file_index  position_ms  speed  updated_epoch`.
  Key = path relative to the library root.
- Written atomically: write `positions.tsv.tmp` → `fsync` → `rename` → `fsync(dir)`.
  On load, a missing/corrupt file falls back to `positions.tsv.bak` (previous good copy).
- Save triggers: pause, seek, chapter change, book switch, leaving the player, sleep-timer
  stop, screensaver entry, exit/signal, and every 60 s while playing. Never more often
  (flash wear, wakeups). Seeks while playing are coalesced and flushed within 2 s.
- The saved position is what the listener has *heard* (decode position minus the sink's
  buffered audio), and resuming a reopened book rewinds 2 s like resuming after a pause.
- The player holds a pointer into the Library's `Book` array, so it unloads its book
  (saving first) before anything re-sorts or rescans that array.
- Library cache (`library.tsv`) keyed by path + size + mtime so FFmpeg probing happens
  only for new/changed files; thumbnails as raw 8-bit files named by a hash of the key.

## D9. Packaging, launch & crash safety

**Packaging:** one zip unzipped onto the Kindle's USB root (layout in RESEARCH.md §2).
Entry points: a **scriptlet** `documents/Aloud.sh` (`# DontUseFBInk`) — primary, because
classic KUAL is dead on FW ≥ 5.19.4 — plus `extensions/aloud/{config.xml,menu.json}` for
KUAL/KUALA/KUAL Next users. A KPM package later. No MRPI `.bin` (we never write outside
`/mnt/us`).

**Launcher** (`extensions/aloud/aloud.sh`), modelled on KOReader's "framework kept
running" mode (RESEARCH.md §3) because the stock power and Bluetooth services must stay
alive for audio:
1. Re-exec from `/var/tmp`; single-instance lock.
2. Dump `/dev/fb0` for restore; `disableEnablePillow disable`; `killall -STOP awesome`;
   `stop statusbar` if that job exists; `killall -STOP volumd` (USB mass storage would yank
   the files we're playing).
3. Run `bin/aloud`.
4. **Always** (in a `trap … EXIT INT TERM HUP`, so also after a crash): `killall -CONT
   volumd awesome`, `start statusbar` if stopped, restore fb dump, `disableEnablePillow
   enable`, `lipc-set-prop com.lab126.appmgrd start app://com.lab126.booklet.home`,
   undo any `preventScreenSaver`.

The binary itself grabs its input devices (`EVIOCGRAB`) and handles SIGTERM/SIGINT/SIGHUP
by saving state and exiting cleanly.

## D11. Orientation & touch mapping

- **Never change the framebuffer rotation** (the stock X server is only paused, and it
  breaks if the fb is rotated under it). Layout is computed from the current
  `view_width × view_height`; portrait is the designed layout, landscape (Oasis/Scribe held
  sideways) gets a two-column variant (cover left, controls right).
- Touch → screen: read `EVIOCGABS` min/max for X/Y, normalise to 0..1, swap axes when the
  raw aspect ratio disagrees with the view's, then apply FBInk's `rotation_map`
  (KUAL Next's approach). FBInk has no swap/mirror quirks for Kindles.
- Accept both multitouch protocols; a contact ends on `ABS_MT_TRACKING_ID -1` **or**
  `BTN_TOUCH 0` (KT4 never sends the former).
- Page-turn keys (Oasis 104/109, reversed vs Voyage) → previous/next page in lists,
  skip back/forward in the player.

## D10. Testing strategy

- **Host simulator build** (`make sim`, macOS/Linux, native clang): same code with a
  `platform_sim.c` backend — the canvas is written to PNG files, input comes from a
  scripted event list, audio goes to a WAV file or null sink. Every screen gets a golden
  screenshot test.
- **Unit tests** (`make test`): library discovery & natural sort, metadata/chapter
  extraction, position math across multi-file books, speed changes, seek clamping,
  sleep timer, persistence (atomic write, corrupt-file recovery), touch decoding for both
  multitouch protocol A and B and every axis-swap/mirror quirk, hit-testing.
- **Fixtures** are generated at test time with the host `ffmpeg` (sine tones with
  chapters/tags/cover) — no binary blobs in git.
- **ARM binary checks:** the static ARM build is inspected (`file`, size budget) in CI; it
  cannot be executed on the Mac (no qemu-user on macOS).
- **On-device checklist** (`docs/DEVICE-TESTING.md`, to be written) for what only real
  hardware can verify: audio path per model, refresh quality, suspend behaviour, battery
  drain per hour.

## D13. Background playback: keep listening while reading in the stock reader

**Goal (2026-11-03):** listen while reading, without making the Kindle lag and
without any way to leave it in a broken state. Controls while reading are allowed only if
they cost nothing.

**Mechanism.** "Play in background" in the player's top bar. The process stays alive but:
- **closes** its evdev devices (not just un-`EVIOCGRAB`s them: an open but ungrabbed fd
  would wake us on every page-turn tap) and never touches the framebuffer;
- tells the launcher with `SIGUSR1`; the launcher, which owns every Kindle-UI change,
  restores the passcode flag, status bar and the saved screen exactly as on exit;
- tells the audio thread (`player_set_background`): no per-second notifications (the main
  loop then has **no timers at all** while playing; the audio thread autosaves itself),
  2048-frame write slices instead of 512 (4× fewer wakeups/syscalls), and `nice +5` on the
  audio thread (per-thread on Linux; the helper spawned from it inherits it). Under full
  contention +5 still leaves ~25 % of the core, many times what decoding needs, and the
  mixer buffers seconds, so the reader always wins without audio dropouts.

**Confirmed hand-off (issue #2, 2026-12-09).** The launcher answers the `SIGUSR1` with
a `SIGUSR1` of its own *before* it starts restoring the UI. If aloud hears nothing for
3 s (the launcher is gone, or was started with the signal ignored or blocked, which a
shell cannot undo), nobody will ever give the screen back, so aloud re-grabs input,
repaints the player and shows "Background playback could not start" instead of
leaving a frozen picture with the status bar hidden. A confirmation that arrives after
that still wins: the launcher is then painting the Kindle UI, so aloud steps aside. The
wait is one bounded `poll()` timeout per request; nothing runs once it is confirmed.
aloud also unblocks its own signals at start, and the launcher logs the signal masks it
inherited (`aloud.log`: `launcher signals SigBlk/SigIgn/SigCgt`).

**A launcher that can always hear (2026-12-09).** Ignored signals and the blocked-signal
mask survive `exec`, so the launcher inherits them from whatever started it (the
scriptlet runner, KUAL's JVM, KOReader), and a shell can neither unblock a signal nor
trap one that was ignored at its start. When the launcher re-executes itself from
`/var/tmp` it therefore goes through `aloud --reset-signals-exec <script>`, which
unblocks SIGUSR1/SIGUSR2, resets them to their default action and then `execv`s the
script (through `/bin/sh` if the copy isn't directly executable). Nothing else is
touched. `aloud --probe` is asked first; if the binary can't run, the launcher falls
back to the plain re-exec. `tests/test_handoff.sh` runs the real main loop against the
real launcher on a host and covers: confirmed, started with the signals ignored,
started with them blocked, a launcher that can't hear (3 s fallback), a late answer and
a dead launcher.

**Coming back.** Opening Aloud again (KUAL or the scriptlet) finds `/var/tmp/aloud.bg`
and sends `SIGUSR2` to the running launcher instead of starting a second instance; the
launcher takes the screen (passcode stash, fb dump, status bar off) and only then sends
`SIGUSR2` to aloud, which re-reads the framebuffer state (`fbink_reinit`: the reader may
have rotated it), re-grabs input and repaints with GC16.

**Zero-cost controls.** KUAL items "Play / Pause", "Back 30 s", "Forward 30 s" write one
line into a FIFO (`/var/tmp/aloud.ctl`) that aloud polls (`toggle`, `pause`, `back`,
`fwd`, `prev`, `next`). Nothing runs while reading.

**Inside the reader.** Amazon's reader can't be extended without writing to the system
partition, which we never do. KOReader can: `extras/koreader/aloud.koplugin` (shipped in
the zip under `extensions/aloud/koreader/`) adds those commands to KOReader's Tools menu
and as Dispatcher actions for any gesture. It opens the FIFO write-only + non-blocking
first (ENXIO/ENOENT = Aloud isn't listening: say so instead of hanging), then writes
through an O_RDWR descriptor so the write can never raise SIGPIPE in KOReader, which
doesn't ignore it. It then shows `/var/tmp/aloud.state` ("playing|paused, chapter,
book"), which aloud rewrites in RAM only when it changes. No timers on either side.
Rejected: listening to the touchscreen ungrabbed for a gesture (wakes on every tap,
collides with the reader's own gestures) — exactly the lag ruled out by design.

**Safety rules.**
- Launcher cleanup repaints the saved screen only if Aloud is in front; in the background
  the user is reading and the dump would be stale. The passcode flag is restored in every
  exit path, and cleanup ignores further signals until it is done.
- A cable plugged in while in the background (powerd `charging`, the same signal KOReader
  uses) saves and exits: USB drive mode takes `/mnt/us` away from under the open book and
  our own binary, and two writers on the vfat would risk corruption. Wall chargers stop
  background playback too; that is the price of never racing volumd. Exception: when
  volumd is SIGSTOPped (KOReader does that while it runs) USB drive mode can't happen,
  so we keep playing — reading in KOReader while charging works.
- Paused in the background for 10 min (sleep timer, KUAL pause, BT gone) → save and exit,
  so a forgotten Aloud never holds memory or a Bluetooth stream.
- The per-launch copy of the launcher (`/var/tmp/aloud-launcher-<pid>.sh`) means a second
  launch never overwrites a script that is running.

Verified on the host by `tests/test_launcher.sh` (real launcher, fake aloud) and the C
suite; on-device checks in DEVICE-TESTING.md Phase 5.

## D14. MP4/M4B audio without libavformat's per-frame index

libavformat's mov demuxer keeps an `AVIndexEntry` (24 B) and, since FFmpeg 7.1, a
per-sample `MOVTimeToSample` (12 B) for **every** audio frame while the file is open, and
builds a second index while applying the edit list. Measured on a reference 8.6 h M4B
(1.33 M AAC frames): **113 MB peak**, ~90 MB held — a fifth of a PW5's RAM, which
background playback would hold while the stock reader runs.

`src/mp4lite.c` reads the first sound track itself: run-length tables (stts, stsc, stco/
co64) in memory (~10 KB for that book), stsz streamed from the file through a 4 KiB
window, AAC packets handed straight to libavcodec with the `esds` AudioSpecificConfig as
extradata, edit-list priming dropped via `AV_PKT_DATA_SKIP_SAMPLES` like libavformat does.
Result on that book: **4.7 MB peak, open 2 ms instead of 55 ms**; PCM bit-identical to
libavformat from the start, seeks land as close or closer (tests/test_main.c).

Scope is deliberately narrow — non-fragmented file, AAC (`mp4a`/`esds`, OTI 0x40/0x66-68),
at most one non-empty edit. Anything else returns an error and the decoder silently uses
libavformat (`ALOUD_NO_MP4LITE=1` forces that). Every size from the file is bounds-checked;
4,000 mutated M4Bs ran clean under ASan/UBSan. `decoder_probe` (library scan) still uses
libavformat, but only once per new or changed file: embedded chapters are cached in
`state/chapters.tsv` (with a `# end` marker; a truncated file is ignored and the books
re-probed). Before that, books with chapters were re-probed at every launch — measured on
the PW5 as a 107 MB `VmHWM`; on the host the warm launch went from 118 MB to 28 MB.

The resampler is now rebuilt whenever a decoded frame's rate/format/channels differ from
what it was built for (HE-AAC reports its SBR rate only after the first frame).

## D15. Fonts: a small Latin base, optional language packs

The main zip ships only Literata + Inter, trimmed by `scripts/fetch-deps.sh` (pinned
fonttools) to Latin incl. Vietnamese, Greek, Cyrillic and the UI's symbols, without hinting
(stb_truetype ignores it) but with kerning: 1.48 MB → 0.58 MB, which is also heap the app
no longer holds, since base fonts are read fully into RAM. The zip went from 6.1 MB to
1.4 MB. Arabic and Chinese/Japanese are separate release assets (`make fontpacks`) that
unzip into `extensions/aloud/fonts/`; `text_init` loads whatever is present, and without a
pack those characters draw as "?". Most users never need them, and the CJK pack alone is
4 MB.

### Chinese and Japanese: a trimmed, memory-mapped Noto Sans CJK

Book titles and chapter names come in any language, and CJK is the largest group the
Latin/Greek/Cyrillic primaries and the Noto Arabic fallback could not draw (they showed
"?"). Glyph lookup is now a chain: primary font → per-style fallback (Arabic) → CJK
(Regular for regular styles, Bold for bold ones).

- **Size.** The full Noto Sans CJK SC OTF is 16 MB per weight. `scripts/fetch-deps.sh`
  trims it with a pinned fonttools to GB 2312 + JIS X 0208 + Big5 level 1, kana, CJK
  punctuation and full-width forms (10,898 code points, `scripts/cjk-charset.py`):
  2.5 MB per weight (a 4 MB pack). Rarer characters draw as "?" like any missing glyph.
- **Memory.** The CJK faces are `mmap`ed read-only instead of copied to the heap: only the
  outline pages of glyphs actually drawn are read, and clean pages can be dropped under
  pressure, so an all-Latin library costs nothing; the glyph LRU caches what is drawn.
- **Scale.** Fallback faces are scaled to the primary font's em size, not by
  `stbtt_ScaleForPixelHeight`: Noto's tall vertical metrics made Arabic (and would make
  CJK) visibly smaller than adjacent Latin text.
- **Wrapping.** CJK has no spaces, so `text_draw_wrapped` breaks between CJK characters,
  keeping closing punctuation and the long-vowel mark off the start of a line.

**Rejected:** the firmware's own CJK fonts under `/usr/java/lib/fonts` (no download cost,
but not verified on every model and firmware — reliability first); the full 16 MB fonts
(+30 MB zip, for characters no title uses); Korean (Hangul would add ~1 MB per weight;
add it when someone asks).
