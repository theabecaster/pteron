#!/bin/sh
# Hands a phone's code to the Beacon that is installed on this Mac or Linux computer, so that the
# phone may read agents' answers (Relay/README.md, step 12). The phone app carries this file and
# starts it in a tab as `/bin/sh -c <this file> rexduo-setup`, when the person taps Allow. On
# Windows the app starts Beacon itself.
#
# The code is no argument. This script turns the echo off, asks for the code with a program-status
# record, as setup.sh does, and the app types it. It goes to Beacon in a private file that is
# deleted at the end, and is never printed. Exit codes: Beacon's own (0 taken, 1 refused, 2 it
# doesn't know the command), 3 no Beacon here, 10 no code came, 15 no private folder could be made.
set -eu
set -f
umask 077
PATH=/usr/bin:/bin:/usr/sbin:/sbin:/run/current-system/sw/bin
LC_ALL=C
export PATH LC_ALL

BEACON="Pteron Beacon"
# The folder names the app had before. One it could not rename itself keeps its old name.
EARLIER_APP_NAMES="Rex DUO Beacon.app:Rex DUO Helper.app"
BIN_NAME="rex-duo-helper"
# How long the app has to type the code.
CODE_SECONDS=60

TTY_STATE=""
DIR=""

cleanup() {
  c_code=$?
  set +e
  trap - EXIT
  trap '' HUP INT TERM
  if [ -n "$TTY_STATE" ]; then stty "$TTY_STATE" 2>/dev/null; fi
  if [ -n "$DIR" ]; then rm -rf "$DIR"; fi
  exit "$c_code"
}

fail() {
  printf '%s\n' "$2" >&2
  exit "$1"
}

# Sets HELPER to the installed program, or to nothing.
find_helper() {
  HELPER=""
  if [ "$(uname -s)" != Darwin ]; then
    if [ -x "$HOME/.local/bin/$BIN_NAME" ]; then HELPER="$HOME/.local/bin/$BIN_NAME"; fi
    return 0
  fi
  IFS=:
  for fh_app in "$BEACON.app" $EARLIER_APP_NAMES; do
    for fh_dir in /Applications "$HOME/Applications"; do
      fh_bin="$fh_dir/$fh_app/Contents/MacOS/$BIN_NAME"
      if [ -z "$HELPER" ] && [ -x "$fh_bin" ]; then HELPER="$fh_bin"; fi
    done
  done
  unset IFS
}

# Sets CODE to the line the app types. The terminal keeps the time, as in setup.sh: a read that gets
# nothing for a second ends without a line, and what came so far is kept.
read_code() {
  rc_none="The code did not come. Nothing was allowed."
  # The shell's own printf: the code must not be in another program's arguments.
  [ "$(command -v printf)" = printf ] || fail 10 "$rc_none"
  # What was typed before this moment is dropped.
  stty -icanon icrnl min 0 time 0 2>/dev/null || fail 10 "$rc_none"
  cat >/dev/null 2>&1 || :
  stty min 0 time 10 2>/dev/null || fail 10 "$rc_none"
  printf 'Waiting for the code from the phone…\n'
  # The record that asks for it. Its title is `code`, in base64.
  printf '\033]7501;id=rexduo-setup:app=rexduo-setup:state=working:title=Y29kZQ==\033\\'
  rc_left="$CODE_SECONDS"
  CODE=""
  rc_line=0
  while [ "$rc_left" -gt 0 ] && [ ${#CODE} -le 64 ]; do
    rc_part=""
    if IFS= read -r rc_part; then rc_line=1; fi
    CODE="$CODE$rc_part"
    [ "$rc_line" = 0 ] || break
    rc_left=$((rc_left - 1))
  done
  [ "$rc_line" = 1 ] || fail 10 "$rc_none"
}

main() {
  trap cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  find_helper
  [ -n "$HELPER" ] || fail 3 "$BEACON is not installed here."
  TTY_STATE="$(stty -g 2>/dev/null)" || TTY_STATE=""
  [ -n "$TTY_STATE" ] || fail 10 "This needs a terminal."
  stty -echo 2>/dev/null || fail 10 "This needs a terminal."
  DIR="$(mktemp -d "${TMPDIR:-/tmp}/rexduo-allow.XXXXXX")" || DIR=""
  [ -n "$DIR" ] || fail 15 "No private folder could be made. Nothing was allowed."
  read_code
  printf '%s' "$CODE" >"$DIR/code" || fail 15 "The code could not be handed over. Nothing was allowed."
  CODE=""
  m_code=0
  "$HELPER" allow-agents --setup-nonce-file "$DIR/code" </dev/null || m_code=$?
  exit "$m_code"
}

main "$@"
