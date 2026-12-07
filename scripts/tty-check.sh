#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# A walk through what dkconsole draws, to run by hand on a real console and look at.
#
#   scripts/tty-check.sh [IMAGE.png] [ICAT-COMMAND]     (--help says more)
#
# Run it on the console you are testing (tty8, say), logged in as a normal user. It prints what it
# is about to do, does it, and waits for Enter so you can look. At the end it prints the console's
# log lines about pictures. IMAGE defaults to the newest PNG in ~/Pictures; ICAT-COMMAND to ticat or
# icat (the kitty-graphics one, not the sleuthkit icat).
#
# Nothing here changes any setting. The answers and the console's log are saved in ~/tty-check-DATE.log.

usage() {
    cat <<'USAGE'
usage: tty-check.sh [IMAGE.png] [ICAT-COMMAND]
       tty-check.sh --help

Walks through what dkconsole draws, step by step, on the console you run it on, and asks you at each
step whether it looked right. Run it on the real VT (tty8, say), logged in as a normal user. It
changes no setting.

  IMAGE.png      the picture to show. Default: the newest PNG in ~/Pictures.
  ICAT-COMMAND   the kitty-graphics icat to use, with its path if it is not on PATH, for example
                 /stuff/git/util-terminal/zig-out/bin/ticat or "kitten icat". Default: the first of
                 ticat, kitten icat and icat found (the sleuthkit icat is not one).
                 It must accept --transmit=raw and --clear, as ticat does; without them steps 4-9
                 are skipped or fail.

environment:
  DKCONSOLE_UNIT   the systemd unit(s) whose log is shown at the end, separated by spaces.
                   Default: every dktty unit that is running.

examples:
  sh scripts/tty-check.sh
  sh scripts/tty-check.sh ~/Pictures/photo.png
  sh scripts/tty-check.sh ~/Pictures/photo.png /stuff/git/util-terminal/zig-out/bin/ticat
USAGE
}
case ${1:-} in
    -h | --help | help) usage; exit 0 ;;
    -*) printf 'tty-check.sh: unknown option %s\n' "$1" >&2; usage >&2; exit 2 ;;
esac

img=${1:-}
icat=${2:-}
[ -n "$img" ] || img=$(ls -t "$HOME"/Pictures/*.png 2>/dev/null | head -1)
if [ -z "$icat" ]; then
    for c in ticat "kitten icat" icat; do
        command -v "${c%% *}" >/dev/null 2>&1 || continue
        # The Sleuth Kit also has an icat, which reads files out of disk images.
        [ "$c" != icat ] || icat --help 2>&1 | grep -qi 'kitty\|--transmit' || continue
        icat=$c
        break
    done
fi
# Not every icat can be told to send raw pixels (kitten's cannot).
raw=
# shellcheck disable=SC2086
if [ -n "$icat" ] && $icat --help 2>&1 | grep -q -- '--transmit\b'; then raw=--transmit=raw; fi

step() { printf '\n== %s\n' "$1"; }
wait_key() { printf '   [Enter to go on] '; read -r _ || true; }
ask() { printf '   %s (y/n) ' "$1"; read -r a || a=n; printf '%s %s\n' "$a" "$1" >>"$log"; }

log=$(mktemp)
report="$HOME/tty-check-$(date +%Y%m%d-%H%M%S).log"
printf 'dkconsole check on %s, TERM=%s, %s columns x %s rows\n' "$(tty)" "$TERM" "$(tput cols)" "$(tput lines)"
printf 'image: %s\nicat:  %s\n' "${img:-none}" "${icat:-none}"

step "1. Colors, bold, underline, and a box of characters"
printf '\033[1mbold\033[0m \033[4munderline\033[0m \033[7mreverse\033[0m \033[3mitalic\033[0m\n'
for i in 0 1 2 3 4 5 6 7; do printf '\033[4%sm  \033[0m' "$i"; done; printf '\n'
for i in 0 1 2 3 4 5 6 7; do printf '\033[10%sm  \033[0m' "$i"; done; printf '\n'
printf 'box: \342\224\214\342\224\200\342\224\200\342\224\220  \342\224\202ab\342\224\202  \342\224\224\342\224\200\342\224\200\342\224\230   wide: \344\270\255\346\226\207  accents: \303\251\303\250\303\274\n'
ask "Do the colors, styles and box characters look right?"

step "2. Scrolling: 200 numbered lines, then the screen should end at 200"
i=1; while [ $i -le 200 ]; do echo "line $i"; i=$((i+1)); done
ask "Did it scroll smoothly and end at line 200 with no gaps or stale text?"

step "3. Status bar and edges"
printf 'Look at the top/bottom row: the host name and the time should have a space before the screen edge.\n'
ask "Is there space at both ends of the status bar (if it is on)?"

if [ -n "$img" ] && [ -n "$icat" ]; then
    step "4. A picture, sent as raw pixels"
    # shellcheck disable=SC2086
    $icat $raw "$img"
    ask "Is the picture whole and in the right colors?"

    step "5. Typing and the cursor over the picture: this writes text on top of it for 8 seconds"
    printf 'Watch the picture: no black lines, no flashing.\n'
    n=0; while [ $n -lt 40 ]; do printf '\033[s\033[5;3Htyping %s \033[u' "$n"; n=$((n+1)); sleep 0.2; done
    ask "No black lines through the picture and no flashing?"

    step "6. Move the mouse over the picture and past its edges, including the top and bottom of the screen"
    wait_key
    ask "No trails left by the pointer, and no black lines?"

    step "7. The picture again, sent as the PNG file (the console decodes it)"
    clear
    # shellcheck disable=SC2086
    $icat "$img"
    ask "Is the picture there (a blank line means the console refused it; see the log lines below)?"

    step "8. Five pictures in a row, then idle for 10 seconds (the flicker you saw came after several runs)"
    clear
    n=0; while [ $n -lt 5 ]; do $icat $raw "$img"; n=$((n+1)); done
    printf 'Idle: watch for flashing as the cursor blinks.\n'
    sleep 10
    ask "No flashing or flicker while it idled?"

    step "9. Text under a picture: the picture is drawn over text, and clearing it must bring the text back"
    clear
    n=1; while [ $n -le 30 ]; do printf 'text under the picture, line %s\n' "$n"; n=$((n+1)); done
    printf '\033[H'
    # shellcheck disable=SC2086
    $icat $raw "$img"
    printf '   [Enter to remove the picture] '; read -r _ || true
    $icat --clear 2>/dev/null || printf '\033_Ga=d;\033\\'
    ask "Are the pictures gone, with the 'text under the picture' lines showing where it was?"
else
    printf '\nNo image or no kitty icat found: steps 4 to 9 skipped. Pass the image and command as arguments.\n'
fi

step "10. Help overlay and screenshot"
printf 'Press Shift+F1 (or Ctrl+Alt+H) now, read it, press any key. Then press Print Screen once.\n'
wait_key
ask "Did the key help show with colors and spaces between the keys and the text?"

step "Log lines from the console about pictures (last 10 minutes)"
# Inside a console the terminal is a pty (/dev/pts/N), so the VT cannot be read from `tty`. Use the
# dktty units that are running; if there are several, they all go in the log.
units=${DKCONSOLE_UNIT:-$(systemctl list-units 'dktty*' --state=active --plain --no-legend 2>/dev/null | awk '{print $1}' | tr '\n' ' ')}
unit_args=
for u in $units; do unit_args="$unit_args -u $u"; done
unit=${units:-none}
# shellcheck disable=SC2086
if [ -n "$unit_args" ] && lines=$(journalctl $unit_args --since "-10 min" --no-pager 2>/dev/null); then
    printf '%s\n' "$lines" | grep -i "picture\|decoder\|kitty\|screenshot\|warn\|error" | tail -15 | cut -c1-220
else
    printf '(no journal access: run `journalctl -u UNIT` yourself, units: %s)\n' "$unit"
fi

step "Your answers"
cat "$log"
{
    printf '%s on %s, TERM=%s, %s x %s, units: %s\n' "$(dkconsole-test --version 2>/dev/null || dkconsole --version 2>/dev/null)" "$(tty)" "$TERM" "$(tput cols)" "$(tput lines)" "$unit"
    printf 'image %s, icat %s\n\nanswers (y or n, then the question):\n' "${img:-none}" "${icat:-none}"
    cat "$log"
    printf '\nconsole log:\n'
    [ -n "$unit_args" ] && journalctl $unit_args --since "-15 min" --no-pager 2>/dev/null | grep -v "reading it again\|settings:" | tail -60 | cut -c1-240
} >"$report" 2>&1
printf '\nSaved to %s : give that file to Claude, and say what looked wrong.\n' "$report"
rm -f "$log"
