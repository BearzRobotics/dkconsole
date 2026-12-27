# dkconsole

A text console for Linux virtual terminals that replaces `agetty`: it draws a login prompt
on the display (KMS/DRM, no X or Wayland), reads the keyboard from evdev, runs the login
program on a pseudo-terminal and shows its output with a real terminal emulator
(DKTermCore, on libghostty-vt). If it cannot start, cannot take the display, cannot start
a login, or crashes three times within a minute, it hands the VT to a plain text getty.

DKConsole is independent of the DKDE desktop. It builds with Zig 0.17.1 and no system libraries.
The specification is `ai/DKCONSOLE-SPEC.md`.

```
zig build                                   # zig-out/bin/dkconsole
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe    # static, for a rescue system
zig build test
zig build test -Dtarget=x86_64-linux-musl  # the same, in the build that releases ship
scripts/qemu-console-test/run               # boots it in QEMU
```

A plain `zig build` is a Debug build: fine for `zig build test`, but far too slow to run on a real
screen (a full-screen frame takes about a second). Anything you put on a display, to try or to keep,
should be built `-Doptimize=ReleaseSafe`, which keeps the safety checks and turns optimization on.

## Running

`dkconsole --vt N` runs one console on VT N. `zig build` installs the service files too, under the
install prefix: dinit services `etc/dinit.d/dktty1` to `dktty9` and the systemd unit
`lib/systemd/system/dktty1.service` to `dktty9.service`. `-Ddinit-dir=` and `-Dsystemd-dir=` change those paths, for
a package that wants `/etc/dinit.d` with prefix `/usr`. For SysV init see
`data/sysvinit/inittab-dkconsole`.

The build makes service files for VT 1 to 9 only. For another VT (`--vt` takes 1 to 63) copy one and put the
number in place of `@VT@` in `data/dinit.d/dktty.in` or `data/systemd/dktty.service.in`:
`sed "s/@VT@/10/g" data/systemd/dktty.service.in | sudo tee /etc/systemd/system/dktty10.service`.

Nothing is enabled by default. A distribution chooses which VTs get dkconsole, and leaves
agetty on the rest:

```
dinitctl stop tty5; dinitctl start dktty5       # dinit: dkconsole instead of agetty on VT 5
dinitctl enable dktty5                          # ...and at every boot (disable tty5 first)
systemctl disable getty@tty1; systemctl enable --now dktty1    # systemd; --now starts it at once
```

Under systemd, only tty1 has a getty by default. On any other VT logind starts one (`autovt@ttyN`) when you
switch to a VT nothing runs on. So enable `dktty<N>` for every VT you want dkconsole on (`enable --now`
starts it now and at every boot), or `systemctl mask autovt@tty<N>` for a VT it should leave alone. A
unit written to `/run/systemd/system` is gone at the next boot and cannot be enabled: use
`/etc/systemd/system` (or the package's `/usr/lib/systemd/system`).

On an SELinux system, a binary copied into place by hand gets a generic label, the service no longer runs as
`getty_t`, and login cannot start a shell (the log shows an AVC denial for `transition`). Run
`restorecon -v /usr/bin/dkconsole` after installing it by hand. On FenrirOS the `selinux-policy-targeted`
package relabels what apk installs, through an apk trigger, and its policy labels `/usr/bin/dkconsole` as
`getty_exec_t`; a file copied in by hand does not go through apk, so the trigger never sees it.

Never run `dkttyN` and `ttyN` (or `getty@ttyN`) on the same VT. The dinit files come from
`data/dinit.d/dktty.in` and the systemd units from `data/systemd/dktty.service.in`. Keep an independent rescue getty on another VT.

## Configuration

Manual pages: `man dkconsole` (commands, keys, pictures) and `man 5 dkconsole.toml` (every setting).
They are in `man/` and installed under `share/man`.

TOML, read with toml-zig: `/etc/dkconsole/config.toml` (`$DKCONSOLE_CONFIG` overrides the path),
with `[console]` for every VT and `[vt.N]` to override keys for one. The shipped defaults and the
meaning of every key are in `data/config.example.toml` (installed to
`share/dkconsole/config.example.toml`). Changes apply to running consoles at once, except
`fallback`, which is read when a console starts. The ones people reach for first: `font`/`font-size`/`scale`, `mode` (a display
resolution such as `1920x1080@60`), `display` (one monitor only; by default all are mirrored), `issue-file` and `login-program`.
The default is the built-in Spleen font, sized for the screen: at least 24 pixels (32 or 64 on dense screens), and 16 only where 80x24 would not fit at 24. `font-size` sets the cell height for the built-in font and for TrueType fonts; a PSF font (`/usr/share/consolefonts`) has
a fixed size of its own and ignores it, so pick another font file for another size.

```
dkconsole config list [--vt N]            what is in effect, and where each value comes from
dkconsole config get [--vt N] KEY
dkconsole config tui [--vt N]             a full-screen menu over all of these (needs a terminal)
dkconsole config set [--vt N] KEY VALUE   checked first; writes nothing if already in effect
dkconsole config reset [--vt N] KEY
dkconsole config fonts                    fonts it can use on this system
```

In the menu, `f` browses for the file or folder on every setting that names one: `background-image`,
`screenshot-dir`, `record-dir` (both under Capture), `font`, `fallback-fonts` (the file joins the list),
`login-program`, `fallback` (the command's arguments are kept) and `issue-file`. Right opens a folder,
Left goes back, Enter takes the selection, typing narrows the list. Enter on the setting itself works
as before.

Writing `config.toml` keeps unknown keys and your comments (toml-zig; comments
inside arrays and inline tables are the one exception), and the file's mode, owner and symlink.
The long commented documentation lives in `config.example.toml`.

If the file is not valid TOML or cannot be read, `config set` and `config reset` change nothing
and say what is wrong, with the line and column; `config list` and `config get` say so and exit
with status 1. A running console keeps the settings it had; one that is starting uses the
defaults.

`color-scheme`, `cursor-style`, `scrollback-lines` and `osc52` are the settings shared with
DKTerm. `colors`, the earlier name of `color-scheme`, still works.

`color-scheme` is `linux` unless you set it: the Linux kernel console's own VGA colours (background
`000000`, text `AAAAAA`, red `AA0000`, bright white `FFFFFF`), so text looks as it did on the plain console.
`campbell` (the default up to 0.7.0-rc6, softer: its black is `0C0C0C`, red `C50F1F`, white `CCCCCC`),
`one-half-dark`, `one-half-light`, `solarized-dark`, `solarized-light`, `tango-dark`, `tango-light`, `breeze`,
`xterm`, `dracula`, `gruvbox-dark`, `nord`, `monokai`, `tomorrow-night` and `catppuccin-mocha` are also built in.
`foreground`, `background`, `cursor-color` and `palette` replace single colours of the scheme.
To keep the old look after updating: `sudo dkconsole config set color-scheme campbell`.

Your own scheme is a file `NAME.toml` (`background`, `foreground`, and `ansi`, 16 colours as `"#rrggbb"`; see
`termcore-schemes(7)` in DKTermCore) in `~/.config/dkterm/schemes` (a user's own), `/etc/dkterm/schemes` or
`/usr/share/dkterm/schemes`, and `color-scheme = "NAME"` uses it. The first one found wins, and a file named
like a built-in scheme replaces it. A user's file is read with that user's rights, once they are logged in, and a
changed file applies at once. A name that is neither built in nor a file gives `linux`, and the log says so.
`osc52` is `false` unless you set it, so only what you select with the mouse can be pasted.

## TERM and COLORTERM

The login gets `TERM=xterm-256color` and `COLORTERM=truecolor`, which describe the emulator
(xterm-compatible: 256 colours, truecolor, mouse, bracketed paste). Keep them unless a program
needs otherwise. `term` and `colorterm` change them, for every VT or one (`[vt.N]`), and apply to
the next login. What each choice does:

| `term` | Colours | Keys | Use it for |
|--------|---------|------|------------|
| `xterm-256color` (default), `xterm`, `xterm-color`, anything else | what the entry says | xterm's, unchanged | nearly everything |
| `linux` | 16 | F1 to F5 and Home/End sent as the kernel console sends them (`ESC [ [ A` to `E`, `ESC [ 1 ~`, `ESC [ 4 ~`) | old programs and scripts that test for `linux` |
| `screen*`, `tmux*` | what the entry says | Home/End as `ESC [ 1 ~` and `ESC [ 4 ~`; the rest xterm's | matching a multiplexer's own entry |

`colorterm` is `truecolor`, `24bit`, or empty to leave `COLORTERM` unset. `login` clears everything but `TERM` from its environment (BusyBox, shadow and util-linux alike), so
dkconsole starts it as `login -p`, which keeps what it was given: only `TERM` and `COLORTERM`, nothing
of dkconsole's own environment. `login-preserve-env = false` turns that off, for a `login-program`
that does not take `-p`. Limits: only these key differences are
translated, and only for plain keys; a name is checked against the installed terminfo
(`config set term` refuses one with no entry, and a login whose `term` has none falls back to
`xterm-256color`, then `xterm`, then `linux`, with a warning in the log); the emulator is the same
whatever `TERM` says, so `TERM=vt100` or `dumb` makes programs ask for less, not the console
act like a VT100.

## System and user settings

`/etc/dkconsole/config.toml` is the system's default. Each user may also keep
`~/.config/dkconsole/config.toml`, which applies while they are logged in on a console and goes
away at logout, so one user can have the status bar on and another off. A user may set how the
console looks and feels (status bar and clock, colors, cursor, scroll bar, padding, font size and
font, visual bell, blank timeout, key repeat, mouse, scrollback, display mode, where screenshots go).
Root is a user like any other: `dkconsole config tui --user`, run as root, edits
`/root/.config/dkconsole/config.toml`. Without `--user` root edits the system's file.

A font the user names is read with the user's own file rights, as the settings file is, and a
screenshot is saved with their rights. What runs a program or uses the console's own rights
(`login-program`, `issue-file`, `fallback`, `term`, `image-memory`, `image-max-megapixels`, `image-shared-memory`, `log-level`) stays with the
administrator, who can also take more away with `locked = "status-bar, ..."`. In the settings menu a
user sees every setting, the administrator's greyed out, and `S` runs the menu again under sudo for the
system's. `dkconsole config set --user KEY VALUE` does the same from the command line.

Two settings of the administrator's decide what the console reads at all:

- `user-settings = false` stops it reading anything of a user's: their settings file, their colour schemes,
  and the fonts, pictures and commands those name.
- `minimal` (on by default): until someone has logged in, the console uses only its built-in font and colour
  schemes and shows no background picture, because the login prompt runs as root before anyone has proved who
  they are. The issue file is still shown. `minimal = false` brings the font, picture and scheme files to the
  login prompt too.

## Copy and paste

Without a mouse, Ctrl+Shift+Space (or Ctrl+Shift+X) opens copy mode: arrows or `hjkl` move a cursor
through the screen and its history (`w`/`b` by words, PageUp/PageDown, Home/End), `v` or Space starts
a selection, `V` takes whole lines, Enter or `y` copies, Esc or `q` leaves. Nothing is sent to the
program while it is on. Inside tmux or screen use their own copy modes.

Drag with the left button to select; the text is copied when you let go. Ctrl+Shift+C or a right
click copies the selection again, and Ctrl+Shift+V, Shift+Insert or a middle click pastes. Each
console has its own buffer, so nothing carries over to another tty. Hold Shift to select while a
program is using the mouse. Shift+F1 (or Ctrl+Alt+H) shows a box listing the console's keys (any key closes it);
`{help}` in `status-left` or `status-right` adds a reminder of it to the status bar.
The kernel console's own keys work as before: Alt+F1 to F12 (or Ctrl+Alt) switch tty, Alt+Left and Right
go to the previous or next one, Scroll Lock holds the output (until pressed again or something is typed; HELD is shown meanwhile) and
Ctrl+Alt+Del reboots.

## Your own keys

The console's keys can be changed in either settings file, or in the menu under Keys:

```toml
[console]
bind-paste = "ctrl+shift+v, shift+insert"   # up to four
bind-copy-mode = "ctrl+alt+space"
bind-blank = "none"                         # no key
```

The names are `bind-copy`, `bind-paste`, `bind-copy-mode`, `bind-help`, `bind-blank`,
`bind-screenshot`, `bind-record`, `bind-scroll-up`, `bind-scroll-down`, `bind-scroll-top`, `bind-scroll-bottom`,
`bind-webcam` and `bind-next-screen` (the administrator's only);
dkconsole.toml(5) lists the keys that can be named. A key that types needs Ctrl, Alt or Super.
Switching tty, Scroll Lock and Ctrl+Alt+Del follow the kernel's keymap. Edits to a settings file take
effect when it is saved; there is nothing to reload.

## Your own commands

Keys of your own can type a command into your current shell, or run it in the background. As many as you
like, one line each:

```toml
[commands]
"ctrl+alt+b" = "background ~/bin/backup.sh"
"ctrl+alt+t" = "shell htop"                    # typed into your shell, then Enter
"ctrl+alt+o" = "app obs"                       # full screen on a tty of its own (dkde-run or cage)
```

- `background` starts it with `/bin/sh`, as the logged-in user, in their home. Its output is not shown. If it is
  not found, not executable or exits with an error, a box says so with the last line it printed
  (Esc or Enter closes it). Logging out ends what it started.
- `shell` is for what you want to see. It goes to whatever has the terminal, so inside an editor it is
  typed into the editor.
- `run` and `type`, the words of 0.6.0, mean the same as `background` and `shell` and still work.
- Both work only inside a login. A command's key takes precedence over the console's own.
- The system's commands apply to everyone; your own come first, and `"none"` turns one of the system's
  off. `locked = "commands"` keeps users from adding any.

In a key's name, `ctrl`, `alt`, `shift` and `super` are joined with `+` and the key comes last:

| Keys | Need |
|---|---|
| `f1`-`f12` `printscreen` `pause` | nothing |
| `insert` `delete` `home` `end` `pageup` `pagedown` `up` `down` `left` `right` | any modifier |
| `a`-`z` `0`-`9` `space` `enter` `tab` `escape` `backspace` | `ctrl`, `alt` or `super` |

Ctrl+Alt+Del and Ctrl+Alt+F1-F12 are the kernel's and cannot be used; on most keyboards Alt+F1-F12 and
Alt+Left/Right switch tty too.

The menu has your commands under Commands (Enter edits, `f` browses for the program, `d` deletes), with
the key names beside them. On a `dkconsole` terminal, press Enter on the Key field and then the keys
themselves; elsewhere, type their names. It says when a key is already in use. The help box lists your
commands. From a shell: `dkconsole config set --user commands.ctrl+alt+b "background ~/bin/backup.sh"`.

## More than one monitor

By default every monitor on the graphics card shows the same console. A monitor plugged in appears by
itself. `display = "HDMI-A-1"` uses that one only.

With `monitors = "separate"` (`sudo dkconsole config set monitors separate`) each monitor has its own
terminal and login:

- **Super+Tab** moves the keyboard to the next one; so does pushing the mouse off the side. The screen
  without the keyboard shows a hollow cursor.
- Ctrl+Alt+F1-F12 switches the whole display: all the screens leave and come back together.
- Unplug a monitor and its login keeps running; Super+Tab shows it on the one that is left.
- If the screen you are typing at ends, nothing you type goes anywhere until you press Super+Tab or
  click, so a half-typed password cannot land in someone else's shell.
- Only the administrator can change the key (`bind-next-screen`), and in this mode `display`, `mode`
  and `mouse` too: two people may be sharing the keyboard.

Monitors on a second graphics card are not used.

## Screenshots and pictures

Print Screen (or Shift+F3) saves a PNG of the screen, with the status bar and any pictures, to
`screenshot-dir` as `dkconsole-ttyN-YYYYMMDD-HHMMSS.png`, readable by its owner only. By default the
picture goes to the logged-in user's `~/Pictures` (or their home if there is none), written with that
user's rights and owned by them. With nobody logged in (the login prompt) nothing is
saved unless `screenshot-dir` names a directory. At most one is saved a second.
Programs that use the kitty graphics protocol, such as `icat`, can show pictures: they are drawn
above the text, scaled to fit, and scroll with it. Only the first frame of an animation is shown.
A picture is decoded by a helper that has no rights and no open files, is limited to `image-max-megapixels` (default 50: an 8K
screen is 33), 5 seconds of CPU and a bounded amount of memory; after a slow one the next pictures are refused for
a while, so a program cannot keep the console busy with them.
A picture may also come through POSIX shared memory (kitty graphics `t=s`), which is much cheaper
than base64 for moving images; this is how dkde-run shows a graphical program in a console. The console
opens the segment with the logged-in user's file rights and removes its name once read (so a program can
remove any segment its own user can open); `image-shared-memory = false` turns it off, and files (`t=f`, `t=t`)
are never taken. A program that set focus reporting (mode 1004) gets `ESC [ I` and `ESC [ O` when the keyboard
comes and goes, a VT switch included.

## Recording

If ffmpeg is installed, Shift+F4 starts a video of the screen and Shift+F4 ends it. It goes to
`record-dir` (by default your `~/Videos`, or your home) as `dkconsole-ttyN-YYYYMMDD-HHMMSS.mkv`,
readable by you only. A red REC at the top right shows it is running; the mark is not in the video.

- It works only inside a login, and ffmpeg runs with that user's rights. Logging out ends it.
- Switching to another tty or blanking the screen pauses the picture; the video holds the last frame.
- It stops after `record-max-minutes` (60). The limit keeps a forgotten recording from filling the disk; 0 turns it off.
- No sound unless `record-audio` is set: `default` records your usual microphone, and the mark
  reads REC+MIC.
- There is no sound. Passwords that are not shown on screen are not in the video.

Without ffmpeg the key says so and nothing else changes.

## Webcam

Shift+F5 sends the screen to a v4l2loopback device, which OBS, a browser or ffmpeg read like a camera. The
module is not part of the kernel: install it for the running kernel (a package, or dkms). To have it at
boot:

```
echo v4l2loopback | sudo tee /etc/modules-load.d/v4l2loopback.conf
echo 'options v4l2loopback devices=4 exclusive_caps=1,1,1,1 card_label=dkconsole-1,dkconsole-2,dkconsole-3,dkconsole-4' | sudo tee /etc/modprobe.d/v4l2loopback.conf
```

Each console (`dktty8`, `dktty9`, ...) takes the first loopback device no other console has open, so with
several devices each tty shows up in OBS as its own camera. One device is enough for one tty at a time; the
second console to ask says every device is in use. Name a device with `webcam-device` to pin a tty to it.

- With `exclusive_caps=1` the device is a camera only while dkconsole holds it open: start the webcam, then
  restart OBS or add the source again.
- `webcam-autostart` starts it at login. `webcam-load-module` (administrator's only, off by default) makes the
  console run `modprobe v4l2loopback devices=4 ...` (the options above) itself when the module is not
  loaded. A failed start is logged.

## Background picture

```toml
[console]
background-image = "~/Pictures/forest.jpg"
background-opacity = 30    # percent of the picture that shows; higher is brighter and harder to read
```

PNG or JPEG, scaled to fill the screen. It can go in `/etc/dkconsole/config.toml` (also shown at the
login prompt; give a full path there) or in a user's own file. Text and coloured areas stay solid.

In `dkconsole config tui`, `f` on `background-image` browses for the picture. With
[util-terminal](https://github.com/BearzRobotics/util-terminal) installed, Tab shows it first.

One picture serves every tty unless a tty is given its own:

```sh
dkconsole config set --user background-image ~/Pictures/forest.jpg          # every tty
dkconsole config set --user --vt 2 background-image ~/Pictures/city.jpg     # tty2 only
```

In the menu, `t` chooses which tty you are editing; this works for any setting. `*` marks what is
set for that tty alone, and `r` takes it back to the value for every tty. Your own picture, even the
one for every tty, wins over the system's.

Cost: one screen-sized copy of the picture (about 8 MB at 1920x1080) for each console that has been
shown, and decoding it once, under half a second for a 3840x2160 JPEG. Repainting is no slower
(measured on a Ryzen 7600X, without the display).

## Status bar

The status bar is on by default, at the top, with a 12-hour clock and US dates. `status-bar = "top"` or `"bottom"` reserves one row for a line of text: host and VT on the left,
network, battery charge, date and time on the right by default (`status-left`, `status-right`, `clock-24h`, `date-format`). The terminal
and the login's window size are one row smaller, so programs never write under it. It costs
one wake-up a minute while its VT is on screen, and nothing otherwise. `status-bar = "off"` removes it.

For the clock without the bar, `clock-overlay` puts it in a corner (`top-left`, `top-right`,
`bottom-left` or `bottom-right`). It covers the text under it instead of taking a row.
`clock-overlay-text` says what it shows (`{date}  {time}`); its colours and clock format are the bar's.

## What it costs

Next to the kernel's own console (what `agetty` logs you in on), on one machine: an Intel N95 mini
PC at 1920x1080 (i915), Linux 7.3.6, dkconsole 0.4.0-rc3 with a status bar and Spleen 24. The grids
differ: 240x67 for the kernel console, 160x44 for dkconsole. Measured 2026-12-06.

| | Kernel console | dkconsole |
|---|---|---|
| Printing 2 MB of text (about 26,000 lines) | 16.7 s | 0.044 s |
| CPU time for that, whole machine | about 16.8 s | about 0.08 s |
| CPU time over 20 s idle, whole machine | 0.04 s | 0.06 s (dkconsole itself: 0.01 s) |

The kernel console draws every line as it arrives. dkconsole takes in all the text but paints only
the newest screen at each refresh; earlier lines are in the scrollback (`scrollback-lines`).

Memory that dkconsole adds, since it stays running after login and `agetty` does not:

- the console on screen: about 8.8 MB for the process after the test, plus 16.6 MB for two screen
  buffers at 1920x1080;
- each hidden console: about 4.4 MB.

The memory the kernel console uses was not measured. For comparison, an `agetty` waiting at its
prompt on the same machine took 1.1 MB.

For that you get scrollback, copy and paste with mouse or keyboard, 24-bit colour, TrueType and
fallback fonts, pictures, a status bar, screenshots, and settings per VT and per user.

Speed depends heavily on the graphics driver. To measure your own machine, run
`scripts/resource-compare.sh` on each console (it needs the `time` from
[util-core](https://github.com/BearzRobotics/util-core), for `--bench`).

## Diagnostics

```
dkconsole report                          what the console sees, to attach to a bug report
dkconsole recovery status [--vt N]        crash record: recent failures, and whether starts go to agetty
dkconsole recovery reset --vt N           clear it (root); does not disturb a running console
dkconsole version
```

The console logs to standard error (your init system's log) and to `/run/dkconsole/ttyN.log`
(1 MiB, then it moves to `ttyN.log.1` and starts over). `/run/dkconsole` is readable by root
only, so run `report` and `recovery status` as root.

A start that does not end cleanly (a crash or `kill -9`) counts as a failure, and so does
falling back because something did not work. Stopping or restarting the service does not.
After the third failure within 60 s every start on that VT goes to the fallback getty until
reboot or `recovery reset`.
`/etc/issue` escapes: `\n \l \s \r \m \v \o \O \d \t \u \U \S \S{VAR} \4 \4{if} \6 \6{if} \e`.
`\e` alone is the ESC byte (`\e[1m`). `\e{name}` is agetty's named colour or attribute: `reset`, `bold`, `halfbright`,
`underline`, `blink`, `reverse`, and the colours `black red green brown blue magenta cyan gray lightgray darkgray
lightred lightgreen yellow lightblue lightmagenta lightcyan white`. A name not in that list is not a colour: it is
dropped with the ESC byte and the rest shows as text. Put `\e{reset}` after every colour.
See `docs/HARDWARE-TESTING.md` before trying it on real hardware.

## Testing in QEMU

`scripts/qemu-console-test/run` boots the static console in QEMU (no root, no KVM needed, Debian
or Ubuntu for the kernel and busybox) and checks: login on a DRM display, typing, idle memory,
a TrueType font changed while it runs, logout and a second login, VT switching, recovery from
`kill -9`, the fallback after repeated crashes, the fallback when there is no display,
`dkconsole report`, and a display-mode and connector change while running. It rebuilds the
console each time. Screenshots of each step are kept
in `~/.cache/dkconsole-qemu`.

```
scripts/qemu-console-test/run           # set up if needed, then run every check
```

## Roadmap

Packaging, so that it can be installed without building by hand:

- **AUR** (Arch Linux): a `PKGBUILD` built from the vendored release tarball.
- **Nix**: a package, and a NixOS module to give VTs to `dkconsole`. The systemd units name
  `/usr/bin/dkconsole` and the fallback is `/sbin/agetty`; neither path suits NixOS as it is.

## Not done

See the spec's open questions: launching a Wayland session from the console
(a required experiment, not a supported workflow) and the stable DKTermCore API.

## Status

0.7.1 (see `CHANGELOG.md`). It has run on real hardware under systemd and dinit; there
is also a QEMU test (`scripts/qemu-console-test/run`). To try it on your machine, start with
`docs/HARDWARE-TESTING.md`.

Release tarballs: `dkconsole-VERSION.tar.gz` is the source (dependencies are fetched by `zig build`);
`dkconsole-VERSION-vendored.tar.gz` also holds every dependency in `zig-pkg/`, so it builds with no
network (`zig build --system zig-pkg`).

## License

Copyright (c) 2026 Dakota James Owen Keeler.

DKConsole is free software under the GNU General Public License, version 2 or (at your option)
any later version (`GPL-2.0-or-later`). It comes with no warranty. See `LICENSE`. Releases up
to 0.3.0 were published under the MIT License.

What is built into the program keeps its own license: DKTermCore (dkterm) is
`LGPL-2.1-or-later WITH Simple-Library-Usage-exception`, toml-zig and libghostty-vt are MIT, and the Spleen font (BSD-2-Clause)'s license is in
`third_party/spleen`.
