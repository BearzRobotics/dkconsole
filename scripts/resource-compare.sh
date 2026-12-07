#!/bin/sh
# What a console costs: run this on a kernel VT (agetty's) and again inside dkconsole, on the same
# machine, and stay on that VT until it ends (a hidden console draws nothing).
#
#   sh scripts/resource-compare.sh
#
# TIME_BIN is util-core's time. The report goes to ~/console-bench-{kernel,dkconsole}.log.
# CPU is counted twice: over the whole machine, because the kernel console may draw in a worker that
# no process is charged for, and for dkconsole's own process.
set -eu

# The installed time if it is util-core's (it has --bench), else a build next to this repository.
if [ -z "${TIME_BIN:-}" ]; then
    TIME_BIN=/usr/bin/time
    "$TIME_BIN" --help 2>/dev/null | grep -q -- --bench || TIME_BIN=$(dirname "$0")/../../util-core/zig-out/bin/time
fi
[ -x "$TIME_BIN" ] || { echo "no time program at $TIME_BIN (set TIME_BIN)" >&2; exit 1; }
[ -t 1 ] || { echo "run this on a console, not into a pipe" >&2; exit 1; }

# The dkconsole among this shell's parents, if there is one.
dk=
p=$$
while [ "$p" -gt 1 ]; do
    case $(cat "/proc/$p/comm") in dkconsole*) dk=$p; break ;; esac
    p=$(awk '/^PPid:/ {print $2}' "/proc/$p/status")
done
if [ -n "$dk" ]; then name=dkconsole; else name=kernel; fi
# The kernel console takes seconds for each print, dkconsole milliseconds.
if [ -n "$dk" ]; then RUNS=${RUNS:-50}; else RUNS=${RUNS:-5}; fi
# A console that is not showing draws nothing and looks hundreds of times faster than it is.
if [ -n "$dk" ]; then
    mine=tty$(tr '\0' '\n' <"/proc/$dk/cmdline" | awk 'f {print; exit} /^--vt$/ {f = 1}')
else
    mine=$(tty | sed 's#^/dev/##')
fi
showing() {
    [ "$(cat /sys/class/tty/tty0/active)" = "$mine" ] && return
    echo "$mine is not the console on screen: stay on it and run this again." >&2
    exit 1
}
showing
log=$HOME/console-bench-$name.log

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
base64 /dev/urandom | head -c 2000000 >"$tmp/text"

hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
# Busy ticks of all CPUs together.
busy() { awk '/^cpu / {print $2 + $3 + $4 + $7 + $8 + $9}' /proc/stat; }
# User plus system ticks of dkconsole (fields counted after the name's closing bracket).
own() { if [ -n "$dk" ]; then sed 's/.*) //' "/proc/$dk/stat" | awk '{print $12 + $13}'; else echo 0; fi; }
secs() { awk -v t="$1" -v hz="$hz" 'BEGIN {printf "%.2f", t / hz}'; }
now() { cut -d' ' -f1 /proc/uptime; }

echo "Idle for 20 seconds: do not touch anything."
b=$(busy); o=$(own); sleep 20; idle_busy=$(($(busy) - b)); idle_own=$(($(own) - o))
# More than a tenth of one CPU while idle: something else is running, and the figures will include it.
if [ "$idle_busy" -gt $((hz * 2)) ]; then
    echo "The machine is busy ($((idle_busy / hz)) CPU seconds in 20). Stop the other work and run this again." >&2
    [ -n "${BUSY_OK:-}" ] || exit 1
fi

showing
b=$(busy); o=$(own); t=$(now)
"$TIME_BIN" --bench --runs="$RUNS" --bench-output=inherit --metrics=all \
    --export-csv="$tmp/bench.csv" "cat $tmp/text"
load_t=$(awk -v a="$t" -v b="$(now)" 'BEGIN {printf "%.2f", b - a}')
load_busy=$(($(busy) - b)); load_own=$(($(own) - o))
showing

{
    echo "console: $name"
    echo "date: $(date)"
    echo "kernel: $(uname -r), CPUs: $(grep -c ^processor /proc/cpuinfo)"
    # Only the running program can say: another dkconsole on PATH may be a different version.
    if [ -n "$dk" ]; then echo "version: $("/proc/$dk/exe" --version 2>/dev/null || echo "unknown (run as root to read it)")"; fi
    echo "size (rows cols): $(stty size)"
    echo "idle 20 s: machine CPU $(secs $idle_busy) s, dkconsole CPU $(secs $idle_own) s"
    echo "$RUNS x cat 2 MB: elapsed $load_t s, machine CPU $(secs $load_busy) s, dkconsole CPU $(secs $load_own) s"
    if [ -n "$dk" ]; then
        echo "dkconsole memory:"
        grep -E '^Vm(RSS|HWM)|^Rss' "/proc/$dk/status"
    fi
    echo "getty, login and console processes (RSS in KB):"
    ps -eo pid,tty,rss,comm | awk '$4 ~ /^(agetty|login|dkconsole)/'
    echo "time --bench:"
    cat "$tmp/bench.csv"
} >"$log"
echo
echo "Saved to $log"
