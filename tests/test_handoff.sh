#!/bin/sh
# Host test for the confirmed background hand-off (ARCHITECTURE.md D13, issue #2).
# Unlike test_launcher.sh, which uses a fake aloud, this runs the real main loop
# (build/host/aloud-sim, touches scripted through ALOUD_SIM_INPUT) next to the real
# package/launcher.sh and checks every way the request can go:
#   1. confirmed            -> aloud stays in the background, a second launch brings it back
#   2. started with the signals ignored or blocked -> still confirmed (the launcher
#      re-executes itself through `aloud --reset-signals-exec`)
#   2c. launcher can't hear -> aloud returns to the player after 3 s, and keeps working
#   3. launcher answers late -> aloud steps aside after all
#   4. launcher is gone     -> aloud returns to the player at once
# In no case may the Kindle be left with nobody owning the screen.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SIM="$ROOT/build/host/aloud-sim"
FIXTURES="${1:-$ROOT/build/test-fixtures}"
FONTS="${2:-$ROOT/third_party/fonts}"
[ -x "$SIM" ] || { echo "handoff test: $SIM not built"; exit 1; }
# Absolute: the launcher and aloud run from other directories.
FIXTURES=$(cd "$FIXTURES" && pwd) || { echo "handoff test: no fixtures"; exit 1; }
FONTS=$(cd "$FONTS" && pwd) || { echo "handoff test: no fonts"; exit 1; }

T=$(mktemp -d "${TMPDIR:-/tmp}/aloud-handoff-test.XXXXXX")
LPID=
cleanup_all() {
  [ -n "$LPID" ] && kill -CONT "$LPID" 2>/dev/null
  [ -n "$LPID" ] && kill -TERM "$LPID" 2>/dev/null
  [ -f "$T/run/aloud-sim.pid" ] && kill -KILL "$(cat "$T/run/aloud-sim.pid")" 2>/dev/null
  rm -rf "$T"
}
trap cleanup_all EXIT

mkdir -p "$T/ext/bin" "$T/ext/state" "$T/run"
cp "$ROOT/package/launcher.sh" "$T/ext/aloud.sh"
chmod +x "$T/ext/aloud.sh"
ln -s "$FONTS" "$T/ext/fonts"
# The launcher starts "$ALOUD_DIR/bin/aloud": record the real pid, then become the sim.
cat > "$T/ext/bin/aloud" <<EOF
#!/bin/sh
case "\$1" in
  --probe|--reset-signals-exec) ;;  # the launcher's own re-exec, not the player
  *) echo \$\$ > "$T/run/aloud-sim.pid" ;;
esac
exec "$SIM" "\$@"
EOF
chmod +x "$T/ext/bin/aloud"
(cd "$FIXTURES/library" && pwd) > "$T/ext/state/library_dir.txt"
echo 1 > "$T/passwd"
mkfifo "$T/run/taps"
# Keep the FIFO open ourselves: a write then never blocks, even if aloud has died.
exec 9<>"$T/run/taps"

export ALOUD_TEST_DIR="$T/ext" ALOUD_TEST_RUN="$T/run" ALOUD_TEST_PASSWD="$T/passwd"
export ALOUD_SIM_INPUT="$T/run/taps"
LOG="$T/ext/state/aloud.log"
FAILS=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi; }
# wait_for CONDITION [TENTHS]: poll up to TENTHS/10 s (default 5 s).
wait_for() { i=0; while ! eval "$1" && [ $i -lt "${2:-50}" ]; do sleep 0.1; i=$((i + 1)); done; eval "$1"; }
count() { grep -c "$1" "$LOG" 2>/dev/null || true; }
aloud_pid() { cat "$T/run/aloud-sim.pid" 2>/dev/null; }
aloud_alive() { p=$(aloud_pid); [ -n "$p" ] && kill -0 "$p" 2>/dev/null; }

# 1236x1648 layout: first library row, then the "Play in background" button in the
# middle of the Player header (on the Library screen that spot is the folder button).
open_first_book() { echo "tap 600 320" >&9; sleep 0.3; }
tap_background() { echo "tap 618 76" >&9; }

start() {  # start [wrapper command...]
  : > "$LOG"
  rm -f "$T/run/aloud-sim.pid"
  "$@" sh "$T/ext/aloud.sh" &
  LPID=$!
  wait_for 'aloud_alive'
  sleep 0.5  # let it paint the Library before the first touch
  if ! aloud_alive; then
    echo "FAIL aloud did not stay up after launch"
    echo "--- aloud.log ---"
    cat "$LOG" 2>/dev/null
    exit 1
  fi
}
stop() {
  kill -CONT "$LPID" 2>/dev/null
  kill -TERM "$LPID" 2>/dev/null
  wait_for '! kill -0 $LPID 2>/dev/null'
  p=$(aloud_pid)
  [ -n "$p" ] && kill -KILL "$p" 2>/dev/null
  LPID=
}

# --- 1. Confirmed hand-off -------------------------------------------------------------
start
check "1 launch: aloud is running" 'aloud_alive'
open_first_book
tap_background
wait_for '[ -f "$T/run/aloud.bg" ]'
check "1 confirmed: launcher marks bg" '[ -f "$T/run/aloud.bg" ]'
check "1 confirmed: aloud went to the background" '[ "$(count "^aloud: background$")" = 1 ]'
check "1 confirmed: passcode lock restored for the reader" '[ -e "$T/passwd" ]'
sleep 3.6  # past BG_ACK_TIMEOUT_MS: a confirmed request must not fall back
check "1 confirmed: no fallback after the timeout" '[ "$(count "did not confirm")" = 0 ]'
check "1 confirmed: still in the background" '[ "$(count "^aloud: foreground")" = 0 ] && [ -f "$T/run/aloud.bg" ]'
sh "$T/ext/aloud.sh"
wait_for '[ "$(count "^aloud: foreground")" = 1 ]'
check "1 second launch brings aloud to the front" '[ "$(count "^aloud: foreground")" = 1 ]'
check "1 foreground: bg flag cleared, passcode stashed" '[ ! -f "$T/run/aloud.bg" ] && [ ! -e "$T/passwd" ]'
tap_background
wait_for '[ "$(count "^aloud: background$")" = 2 ]'
wait_for '[ -f "$T/run/aloud.bg" ]'
check "1 background works again after coming back" '[ "$(count "^aloud: background$")" = 2 ] && [ -f "$T/run/aloud.bg" ]'
stop
check "1 stop: aloud exited with the launcher" '! aloud_alive'
check "1 stop: passcode lock present, pid file removed" '[ -e "$T/passwd" ] && [ ! -e "$T/run/aloud.pid" ]'

# --- 2. Started with the hand-off signals ignored or blocked ------------------------------
# Whatever starts the launcher passes its ignored signals and blocked-signal mask down,
# and a shell cannot undo either. The launcher re-executes itself through
# `aloud --reset-signals-exec`, so background playback must work regardless.
# (start runs these as a background job, so the exec replaces that job's own subshell
# and $LPID is the launcher itself.)
ignore_usr() { trap '' USR1 USR2; exec "$@"; }
block_usr() {
  exec python3 -c 'import os, signal, sys
signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGUSR1, signal.SIGUSR2})
os.execvp(sys.argv[1], sys.argv[1:])' "$@"
}
handoff_works() {  # handoff_works LABEL
  open_first_book
  tap_background
  wait_for '[ -f "$T/run/aloud.bg" ]'
  check "$1: background hand-off confirmed" '[ -f "$T/run/aloud.bg" ] && [ -e "$T/passwd" ]'
  sleep 3.6
  check "$1: no fallback after the timeout" '[ "$(count "did not confirm")" = 0 ] && [ "$(count "^aloud: foreground")" = 0 ]'
  sh "$T/ext/aloud.sh"
  wait_for '[ "$(count "^aloud: foreground")" = 1 ]'
  check "$1: a second launch brings aloud back" '[ "$(count "^aloud: foreground")" = 1 ] && [ ! -f "$T/run/aloud.bg" ]'
  stop
  check "$1: aloud exited, passcode lock restored" '! aloud_alive && [ -e "$T/passwd" ]'
}
start ignore_usr
handoff_works "2a started with USR1/USR2 ignored"
if command -v python3 >/dev/null 2>&1; then
  start block_usr
  handoff_works "2b started with USR1/USR2 blocked"
else
  echo "skip 2b started with USR1/USR2 blocked (no python3)"
fi

# --- 2c. The launcher really can't hear the request ---------------------------------------
# ALOUD_REEXEC=1 skips the re-exec, leaving a launcher that is deaf to USR1: the request
# is lost and aloud must take the screen back by itself.
deaf_launcher() { trap '' USR1; export ALOUD_REEXEC=1; exec "$@"; }
start deaf_launcher
open_first_book
tap_background
wait_for '[ "$(count "^aloud: background$")" = 1 ]'
check "2c lost: aloud asked for the background" '[ "$(count "^aloud: background$")" = 1 ]'
check "2c lost: no fallback before the timeout" '[ "$(count "did not confirm")" = 0 ]'
wait_for '[ "$(count "^aloud: foreground")" = 1 ]' 45
check "2c lost: aloud reports the missing confirmation" '[ "$(count "did not confirm")" = 1 ]'
check "2c lost: aloud took the screen back" '[ "$(count "^aloud: foreground")" = 1 ]'
check "2c lost: launcher still owns the Kindle UI state" '[ ! -f "$T/run/aloud.bg" ] && [ ! -e "$T/passwd" ]'
check "2c lost: aloud and launcher still running" 'aloud_alive && kill -0 $LPID 2>/dev/null'
tap_background  # touches must work again: a second try behaves the same, no hang
wait_for '[ "$(count "^aloud: foreground")" = 2 ]' 45
check "2c lost: touch input works after the fallback" '[ "$(count "did not confirm")" = 2 ] && [ "$(count "^aloud: foreground")" = 2 ]'
stop
check "2c stop: aloud exited, passcode lock restored" '! aloud_alive && [ -e "$T/passwd" ]'

# --- 3. The launcher answers after aloud gave up -----------------------------------------
start
open_first_book
kill -STOP "$LPID"
tap_background
wait_for '[ "$(count "^aloud: foreground")" = 1 ]' 45
check "3 late: aloud gave up and returned to the player" '[ "$(count "did not confirm")" = 1 ] && [ "$(count "^aloud: foreground")" = 1 ]'
kill -CONT "$LPID"
wait_for '[ "$(count "launcher confirmed late")" = 1 ]'
check "3 late: aloud steps aside when the launcher answers" '[ "$(count "launcher confirmed late")" = 1 ]'
wait_for '[ -f "$T/run/aloud.bg" ]'
check "3 late: launcher marks bg, passcode restored" '[ -f "$T/run/aloud.bg" ] && [ -e "$T/passwd" ]'
sh "$T/ext/aloud.sh"
wait_for '[ "$(count "^aloud: foreground")" = 2 ]'
check "3 late: a second launch still brings aloud back" '[ "$(count "^aloud: foreground")" = 2 ] && [ ! -f "$T/run/aloud.bg" ]'
stop
check "3 stop: aloud exited, passcode lock restored" '! aloud_alive && [ -e "$T/passwd" ]'

# --- 4. The launcher is gone ------------------------------------------------------------
start
open_first_book
kill -KILL "$LPID"
wait_for '! kill -0 $LPID 2>/dev/null'
tap_background
wait_for '[ "$(count "^aloud: foreground")" = 1 ]' 15  # at once, not after 3 s
check "4 gone: aloud returns to the player immediately" '[ "$(count "did not confirm")" = 1 ] && [ "$(count "^aloud: foreground")" = 1 ]'
check "4 gone: aloud still running" 'aloud_alive'
kill -TERM "$(aloud_pid)"
wait_for '! aloud_alive'
check "4 gone: aloud saves and quits on SIGTERM" '! aloud_alive'
LPID=

if [ $FAILS -ne 0 ]; then
  echo "handoff test: $FAILS failure(s)"
  echo "--- last aloud.log ---"
  cat "$LOG" 2>/dev/null
  exit 1
fi
echo "handoff test: all checks passed"
