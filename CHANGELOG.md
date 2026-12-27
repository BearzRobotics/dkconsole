# Changelog

## Unreleased

### Fixed

- With separate screens, a screen shown on another screen's monitor (its own was unplugged) no longer leaves
  that monitor dark if the monitor cannot be lent: the console takes its display back and logs it.
- Stopping the separate screens collects a screen process it had to kill, instead of leaving it as a zombie
  until the console ends.
- The screenshot messages for a failed render and for lack of memory no longer say "the directory path is too long".
- The menu's key form, when a key is typed before the console answers, tells the console to stop waiting for a
  key, so the next real key press is not swallowed.
- `webcam-load-module`: modprobe now runs in the background. The console goes on answering the keyboard and
  VT switches while it loads, and the camera starts when it has finished (it is given up on after 5 seconds).
- Taking monitors back from the other screens, on the way to a VT switch, waits at most 300 ms for each
  (it was 1 second); a screen that is slower has its monitor taken from under it.
- A screen process of `monitors = "separate"` follows its log to the new file when the console rotates it,
  and no longer goes silent for good when the log is full.
- The settings menu's picture preview shows a file name with control characters made harmless.
- The README describes all 16 built-in colour schemes, scheme files, `user-settings` and `minimal`.

## 0.7.0

### New

- **More colour schemes, and your own:** `color-scheme` offers 16 built-in schemes (dkterm 0.5.0: tango, breeze, xterm, dracula, gruvbox, nord, monokai and more), and takes the name of a scheme file, `NAME.toml`, in `~/.config/dkterm/schemes` (the user's, read with their rights), `/etc/dkterm/schemes` or `/usr/share/dkterm/schemes`. `config set` and `config check` say when no such scheme exists.
  A changed scheme file applies at once. In `config tui`, Enter on `color-scheme` cycles through the built-in schemes and the scheme files there are.
- **`minimal`** (the administrator's, **on by default**): until someone has logged in, the console uses only its built-in font and colour schemes and shows no background picture, so it parses no font, picture or scheme file before the login. The issue file is still shown. Logging in applies the settings as usual; logging out goes back. **A change for a system that sets `font`, `fallback-fonts`, `background-image` or a scheme file in `/etc/dkconsole/config.toml`:** they now show only after a login; set `minimal = false` for the old behaviour.
- **`user-settings = false`** (the administrator's, in `/etc/dkconsole/config.toml`) stops the console reading anything of a user's: their settings file, their colour schemes, and the fonts, pictures and commands those name. `config set --user` then says it would have no effect.

### Fixed

- A font the administrator names is read by a child process that is given up on after 3 seconds, as a
  user's already was. A font on a drive that hangs (a network mount, a stuck disk) no longer holds the
  console, and with it every VT switch.

## 0.7.0-rc12

- `/etc/issue` colours: `\e{lightcyan}`, `\e{yellow}`, `\e{reset}` and the other names agetty knows now draw
  in colour (bold, underline and the rest too). They were shown as text (`lightcyan}`, `reset}`).

## 0.7.0-rc11

- A drop-down terminal: F12 (`bind-drop-down`) shows or hides a second terminal over the top of the screen,
  logged in as who is logged in there, while the program underneath goes on. `drop-down-height` sets how much
  it covers. It is started when first asked for and ends with the session.

## 0.7.0-rc10

- A console held with Scroll Lock no longer looks hung: it says HELD at the top right, and typing lets the
  output go on, as pressing Scroll Lock again does.

## 0.7.0-rc9

- `shared-clipboard` (on by default): text copied on one console can be pasted on the others the same user is
  logged in on. It is kept in `/run/dkconsole`, readable by root only, until the user's last session ends.
- `blank-power-off` (off by default): a blanked screen also puts the monitor to sleep.
- A `background-image` on a slow disk (one mounted on first use, say) no longer holds up the login prompt and
  the keyboard: it is read in a process of its own and appears when ready.
- Letter shortcuts work on layouts that put letters on punctuation keys: on Dvorak, Ctrl+Shift+V did not paste.
- A keyboard that went away while another device appeared no longer leaves Shift, Ctrl, Alt or a mouse button
  held, nor does one unplugged with keys that were already down when the console came to the front.
- The Caps Lock and Num Lock lamps follow the keys.
- A command that ignores the signal it gets at logout is killed 3 seconds later, instead of running on and
  keeping one of the four command places.
- An ffmpeg that stops by itself during a recording is noticed at once and its error logged, and a stalled
  one no longer puts off `record-max-minutes`.
- A screenshot with a long directory path saves, or says why not.
- With separate screens and no screen holding the keyboard, moving the mouse no longer hands it to another.
- `~/Pictures` and `~/Videos` are found in a home that root cannot look into (NFS with root squashed).
- The console no longer watches a home directory that has just failed to answer, live settings reload keeps
  working after `/etc/dkconsole` is replaced, and pasted text is wiped from memory.
- A `locked` list that cannot be read (an array) locks every setting instead of none, and `config` and the
  menu honour a `[vt.N] locked`.
- A one-pixel-high font with the underline cursor no longer crashes the console.
- `config --user` is refused under `sudo` with your own home, system settings are readable by everyone
  whatever root's umask is, and a held lock on the settings directory delays a save by 5 seconds instead of
  for ever.
- `report` strips control codes from device names, and console fonts are listed once.
- The status bar names what is running: the new `{title}` field is the title the program in front has set
  (OSC 0 or 2), else its name; it is empty at the login prompt. The default `status-left` is now
  `{host}  tty{vt}  {title}  {help}`. A config that sets `status-left` needs `{title}` added.
- Characters no font has are drawn by the console instead of as a box: block and quadrant elements,
  shades, braille, and the prompt, bullet, spinner and check marks terminal programs use. With a console
  font such as Terminus, Claude Code and similar programs now show correctly.

## 0.7.0-rc8

- `dkconsole recovery status` exits 1, not 0, when the crash records are there but the caller may not read them
  (it says to use sudo). A script can now tell "nothing to report" from "could not look".

Documentation audit (the manual pages, the example config and the README now match the code; the audit standard is
in `ai/DOCUMENTATION.md`):

- `dkconsole(1)`: `--screen`, `recovery status [--vt N]`, Shift+F5 (webcam) and Super+Tab, the settings menu's keys,
  the log and crash-record files, `DKCONSOLE_CONFIG`, `DKCONSOLE_DATA_DIR` and `NO_COLOR`, a DIAGNOSTICS section
  (fallback, the SELinux label), and exit status 0 for `report`.
- `dkconsole.toml(5)` and `config.example.toml`: the range of every number setting (`font-size`, `padding`,
  `max-columns`, `max-rows`, `scrollback-lines`, `key-repeat-*`, `blank-timeout`, `record-max-minutes`, `image-*`),
  what a value that is out of range does, the order of the layers, `record-max-minutes = 0`, the rc6 webcam
  behaviour (several devices, one per tty), `webcam-autostart` among the settings a user may set, and separate
  descriptions for `padding`, `max-columns`, `max-rows`, `key-repeat-delay` and `key-repeat-rate`.
- README: `bind-webcam` and `bind-next-screen` in the list of key names, and how to make service files for a VT
  above 9.

## 0.7.0-rc7

- New colour scheme `linux`, the Linux kernel console's VGA palette (background `000000`, text `AAAAAA`,
  red `AA0000`, bright white `FFFFFF`), and it is the **default** `color-scheme`. Campbell's colours read as
  grey, pink and cream next to the plain console. A config that sets no `color-scheme` changes look on
  update; `color-scheme = "campbell"` keeps the old one. A name that is not a scheme now gives `linux`.
  Comes with dkterm 0.4.0.
- Documentation: the README's status and the license of dkterm were out of date; the settings menu help,
  `dkconsole.toml(5)` and `config.example.toml` list the new scheme.

## 0.7.0-rc6

- `record-max-minutes = 0` records without a time limit.
- New setting `webcam-load-module` (default false, administrator's only): load v4l2loopback with modprobe when
  the webcam finds it missing. A webcam that did not start is now logged.
- Each console takes a loopback device no other console has open (`flock`), so several ttys can be webcams at
  once, each its own camera in OBS (load the module with `devices=4`).
- The tests no longer start the real user's webcam (they read the user's settings).
- The reboot key logs the key code and keymap table when it fires.

## 0.7.0-rc5

- Pictures by shared memory (kitty graphics `t=s`) are taken, as well as direct ones. The segment is
  opened with the logged-in user's file rights and removed by the console once read. Files (`t=f`,
  `t=t`) stay refused.
- A program that set mode 1004 is told with `ESC [ I` and `ESC [ O` when the keyboard comes to the
  console and leaves it, a switch to another VT included. Nothing is sent when the mode is turned on.
- New setting `image-shared-memory` (default true, administrator's only) turns the shared-memory
  pictures off.

## 0.7.0-rc4

- The webcam, screenshot and recording keys now say on screen why they did nothing: v4l2loopback not
  loaded, no device, the wrong or an unreadable device; no permission or no room for a screenshot; a
  full disk, a missing directory or a sound server that is not running for a recording. Before, most
  of these were in the log only.

## 0.7.0-rc3

- Shift+F5 turns the console into a webcam (needs the out-of-tree v4l2loopback module, installed and
  loaded with `exclusive_caps=1`), so OBS and the like can record or
  stream it; it goes on while another tty is shown. `CAM` in the status bar says it is on.
- A console that is not allowed to open any keyboard (a security policy, as a rule) hands its tty to
  the plain getty, instead of showing a cursor that takes no keys.
- `app obs` in `[commands]` (or "full screen" in the shortcut form) opens one graphical program on a
  tty of its own and comes back when it exits. Needs dkde-run or cage.
- Mirrored onto a smaller monitor, a laptop's panel is now stretched to fill, with no black border.
- The status bar shows the network link and the battery charge: `{net}` and `{battery}`, in the default
  `status-right`. A warning is shown when the battery falls to 15% and to 5%. A config that sets
  `status-right` itself needs the two names added.

## 0.7.0-rc2

- Every monitor connected to the graphics card now shows the console, mirrored; before, only the first
  did. `display` still picks one. A monitor plugged in or out is noticed as it happens.
- `monitors = "separate"` gives each monitor its own terminal and login. Super+Tab (`bind-next-screen`)
  moves the keyboard between them.
- Making a shortcut in the menu is a small form: the key (press it, on a `dkconsole` terminal), whether
  it runs in the current shell or in the background, and the command. The key names are listed beside it.
- The menu and `config set` say when a key is already in use, by the console or a command, and refuse the
  kernel's.
- Commands are written `shell ...` and `background ...`. `type` and `run` still work.
- `record-audio` records a microphone with the video. Off by default.
- A root login is a session like any other: Print Screen and recording save under `/root`, and root's
  own settings are `/root/.config/dkconsole/config.toml`.
- In the menu, `t` chooses one tty to give settings of its own, such as a background picture.
- With util-terminal installed, Tab in the menu's picture browser shows the picture before it is chosen.

## 0.7.0-rc1

- The screen layout, status bar, corner clock, scroll bar, background, key help, command popup, selection
  and copy mode are now a module, `dkconsole-ui`, that other programs can use. The console should look
  and behave as it did.
- Letters a font lacks are no longer boxes when the font is not the size of a built-in one (such as 14
  pixels tall): the built-in letter is fitted into the cell.
- A command stopped just as it starts, by logging out, no longer keeps running.

## 0.6.0

### New

- **Your own commands:** a `[commands]` table gives keys, as many as you like, to scripts and programs (`run`) or to text typed into the terminal (`type`). A box says when a command cannot be found, is not executable or fails.
- **Corner clock:** `clock-overlay` shows the time and date in a corner, with or without the status bar.
- **Screen recording:** Shift+F4 records the screen to a video when ffmpeg is installed (`record-dir`, `record-max-minutes`).
- In `dkconsole config tui`, `f` browses on every setting that names a file or a folder. Screenshot and recording settings have their own group, Capture.
- **Your own keys:** the `bind-*` settings move or remove the console's keys (copy, paste, copy mode, help, blank, screenshot, scrolling). The help box and `{help}` in the status bar show the keys in force. Letters now follow the keyboard layout in these shortcuts, as they already did in copy mode.

## 0.5.0

A release from a full bug hunt over the code and its tests. **If you run 0.4.0, upgrade:** a program
that sends a picture which crashes the decoder can end the console.

### New

- **A background picture:** `background-image` (PNG or JPEG, scaled to fill the screen) and `background-opacity` (how strongly it shows, default 30). Users may set their own; text and coloured cells stay solid.
- `dkconsole config tui`: press f on `background-image` or `screenshot-dir` to browse for the file or folder. Typing a path still works.
- The kernel console's keys work: Alt+F1 to F12 and Alt+Left/Right switch tty, Scroll Lock holds output, Ctrl+Alt+Del reboots. Alt+F keys and Alt+Left/Right no longer reach programs.

### Security

- In the static binary, a picture that crashed the sandboxed decoder ended the console too (0.4.0 and earlier).
- A user's settings, font or picture file that never answers (a hung network or FUSE mount) can no longer freeze the console and VT switching.
- The console drops root's supplementary groups; the log is no longer lost if it rotates while a user's file is being read; no screenshot is written as root for a user without a passwd entry.
- `locked` works with a setting's older name (`colors`) and in a `[vt.N]` table.
- A picture is never decoded inside the console process, even when no helper can be started.
- Control characters from settings values and file names are no longer written to the log or shown by `report`.
- `fallback-fonts` is limited to 8 files, each read once: a user's long list could use gigabytes of the console's memory.
- The user whose settings apply is the one who logged in. In a root login, `su - someone` made the console adopt that account's settings and keep them, screenshots of root's screen included.
- A settings, font or picture file that is a terminal can no longer become the console's controlling terminal, through which its owner could stop the console later.

### Fixed

- The menu keeps a long value on its own line.
- Typing repaints the rows that changed, not the whole screen.
- The sysvinit example covers tty1 to tty6; `tty-check.sh` and `resource-compare.sh` no longer pick the wrong tool or version.
- With more than 64 pictures, the ones on top are the ones drawn.
- Mouse movement is reported when the pointer changes cell, not for every movement.
- Copy mode's letter keys follow the keyboard layout.
- The cursor no longer disappears on the second half of a wide character, and word movement treats it as one.
- A scroll-bar drag or copy-mode highlight no longer survives a VT switch.
- A settings reload no longer undoes colours a program set.
- Input devices numbered 64 and up are opened, and a keyboard plugged in again is not missed.
- A display device that goes away (a GPU driver replacing simpledrm, a reload) is opened again.
- After a VT switch or mode change a late page-flip event is no longer taken for a new one, and a refused flip is tried again.
- The settings menu fits 80 columns, and the font picker is no longer cut off on large terminals.
- The menu no longer cuts values longer than 256 bytes when editing them.
- `config check` catches a `console` that is not a table, bad values under older names and `[vt.02]`; `config set --user colors` is no longer refused.
- The settings menu ignores keys it has no use for (function keys, Insert, Ctrl+arrows) instead of quitting.
- File names given relatively are saved as full paths, and built-in font names work in `fallback-fonts`.
- `recovery status` and `report` say they need root instead of reporting that nothing happened.
- `config set` and the menu keep text values as text: a colour such as `000000` was stored as the number 0 and then ignored.
- Watches on a user's directories end at logout, only settings files trigger a reload, a symlinked `config.toml` is followed, and deleting a settings file is noticed.
- A user's key repeat no longer stays on the keyboard after logout or on other consoles.
- Ctrl or Alt still held after switching to a console are known there.
- Caps Lock uses the keymap's Shift level for letters, as the kernel does.
- Keymaps' lock and sticky modifiers, CapsShift, and characters placed on Ctrl or Alt combinations work.
- All of the kernel's dead keys work (macron, caron, ring, ogonek and the rest), and a second dead key no longer drops the first.
- Shift+F2 stays blank until the next key press (letting its keys go woke the screen), and Shift or Ctrl are no longer stuck or lost on waking.
- Keymap characters outside Latin-1 (the euro sign, Greek, Cyrillic, Polish and others) can be typed; they typed nothing.
- Changes to `padding`, `max-columns` and `max-rows` apply at once, and at login and logout.
- A picture drawn through placeholder cells (`kitten icat --unicode-placeholder`, tmux) no longer redraws the screen continuously.
- Pressing Shift or Ctrl alone no longer jumps out of the scrollback.
- Mouse clicks report the right row with a status bar: with it at the top, the last row reported as the one above.
- With `visual-bell`, a bell on a hidden VT no longer uses a whole CPU until you return to it.
- `config tui`: a value being typed has a cursor (Left, Right, Home, End, Delete). Before, only the end could be erased, and Delete cancelled the edit.
- A file name pasted with the shell's backslashes or quotes is understood, and `config` refuses a `background-image` that does not exist.
- A picture sized in columns or rows (`c=`, `r=`) shows on a console that has just started and after a logout; it came out empty until something resized the terminal.
- A large picture is no longer refused because of the memory the console itself holds: the decoder's limit counted it.

## 0.4.0

Changes since rc3. For everything since 0.3.1, read the three release candidates below too.

- A picture's z-index is honoured: below zero it goes under the text, far below zero also under coloured cell backgrounds, so a program's menus can sit over a picture. Before, every picture covered the text.
- Dragging works in programs that use the mouse (tmux pane borders and selection, vim): the drag was never reported to them.
- A joined emoji (a program that turns on grapheme clustering, mode 2027) draws its first picture instead of all of them on top of each other.
- The key help says how to use copy mode.
- A crash while the console reads its settings now counts towards the fallback. Before, it was never recorded, so the service manager gave up and the VT had no login.
- **New defaults:** the status bar is on, at the top, with a 12-hour clock and US dates, and the automatic font size is never below 24 pixels unless the screen is too small for 80x24. To get the old behaviour: `status-bar = "off"`, `clock-24h = true`, `date-format = "iso"`, `font-size = 16` (or the size you had).
- **Copy without a mouse:** Ctrl+Shift+Space or Ctrl+Shift+X opens a keyboard copy mode (move with arrows or `hjkl`, `v`/`V` to select, Enter or `y` to copy, Esc to leave).

## 0.4.0-rc3 (release candidate)

Fixes over rc2.

- Manual pages: `dkconsole(1)` (commands, keys, pictures) and `dkconsole.toml(5)` (every setting); installed under `share/man`. A test fails if a setting is missing from the page.
- The console no longer draws frames while idle (the cursor and pointer rows were marked on every pass, so each finished flip asked for another frame: 60 a second). Fixes the flicker at the top of the screen.
- With a picture on screen every change redraws the whole frame (row-only drawing left black lines and pointer trails).
- The console uses Zig's own allocator instead of libc `malloc`: a static musl with mimalloc faulted in `malloc_usable_size` at start.
- `log-level = debug` logs how many frames were drawn each second.
- **`image-max-megapixels`** (default 50) sets the largest picture the terminal decodes; rc2's fixed
  40 refused a 48-megapixel photo. 8K is 33. Administrator-only.
- The console logs why it refused a picture (too big, too soon after a slow one, damaged) and how a
  decoder child ended; the program still only gets `EINVAL`.
- A pointer over a margin of the screen (padding, a height that is not whole rows) no longer leaves
  pixels behind.
- The menu's mode and display lists work for a user who cannot open `/dev/dri` (read from sysfs).
- The status bar keeps a cell clear at both ends.
- The screen is painted before the mode is set when a VT comes back to the front (less flash).
- `scripts/tty-check.sh`: a walk through what the console draws, to run by hand on a real VT; saves a log.
- Font note: a PSF font has a fixed size and ignores `font-size`.

## 0.4.0-rc2 (release candidate)

A bug hunt over the 0.4.0-rc1 code. Fixes, no new features:

- **Picture decoding is contained:** the helper that decodes pictures sent by programs now runs with
  no open files (it had the display, the session's terminal and the logs), as nobody when started as
  root, with no way to gain rights, and limits on memory, processes and CPU time (5 s). Pictures are
  limited to 40 megapixels (an 8K screen), and after a slow decode the next pictures are refused for a
  while, so a program cannot keep the console busy (ten large pictures had stalled it about 13 s).
- **A font that is a FIFO** (or any file that is not a regular file) is refused at once; it hung the
  console, and `config set font`, while waiting for a writer.
- **The system's font** is read with the console's own rights after login again; only a font the
  user's own file chose is read with the user's.
- **A typo in the user's file** keeps their last good settings instead of dropping them; deleting the
  file clears them. An error in the system's file is named as such.
- **Screenshots:** with nobody logged in (or as root) nothing is saved unless `screenshot-dir` names a
  directory; at most one a second.
- **`config check` and the menu's check on leaving** report misspelled setting names (with "did you
  mean"), unknown tables and out-of-range `[vt.N]`.
- Tests: the child decoder's rights, the session lookup through a real pty, logout, hostile picture
  placements, screenshot rules; `zig build test -Dtest-filter=TEXT` runs a subset.
- README and example config: what users may set, screenshots, pictures.

## 0.4.0-rc1 (release candidate)

- **Built-in font is Spleen** (BSD-2-Clause) at 16, 24, 32 and 64 pixels, replacing Terminus. The
  64-pixel size is chosen on very dense screens (a 14-inch 4K laptop gets it). `terminus-16`, `-24`
  and `-32` still select the built-in font of that height.
- **`term` and `colorterm`** set the login's `TERM` and `COLORTERM` (defaults unchanged). The key
  codes follow `TERM` for `linux`, `screen*` and `tmux*`; a `TERM` with no terminfo entry falls back,
  with a warning. See "TERM and COLORTERM" in the README.
- **Status bar:** `status-bar`, `status-left`, `status-right` and `clock-24h`: a row with host, VT,
  date and time, off by default.
- **Colors:** `foreground`, `background`, `cursor-color`, a 16-entry `palette`, `bold-bright`, and
  `status-foreground`/`status-background`, as `#rrggbb`.
- **Layout:** `padding` (pixels) and `max-columns`/`max-rows`; the grid stays centered. The scroll
  bar now sits at the grid's edge.
- **Date and time:** `date-format` (`iso`, `us`, `eu`, `long`) and `clock-seconds`, beside `clock-24h`.
- **`dkconsole config tui`:** a full-screen menu over the settings file, grouped, with a line of help
  for each setting; every change is checked and written as `config set` does. `--vt N` edits one VT.
- **Copy and paste:** Ctrl+Shift+C copies the selection, Ctrl+Shift+V pastes, and a right click
  copies it after a left-button drag (a drag still copies on release; middle click and Shift+Insert
  still paste). The buffer is per console.
- **Input:** `key-repeat-delay`, `key-repeat-rate` and `mouse`. **Power and bell:** `blank-timeout`
  (idle seconds before the screen goes black; any key wakes it; Shift+F2 blanks now) and `visual-bell`.
- **Screenshots:** Print Screen or Shift+F3 saves a PNG of the screen to `screenshot-dir` (default
  `/var/tmp`), mode 0600, and flashes the frame. Not written over an existing file.
- **Pictures:** kitty graphics (`icat`, `kitten icat`) are drawn, PNG included, scaled and clipped to the
  text area, and scroll with it. The PNG is decoded by the zigimg dkde and util-terminal share, in a
  child process.
- **Status bar:** the clock now redraws only the bar once a minute, not the whole screen (which showed
  as a flicker on some displays).
- **Menu:** saving is shown ("Saved: ..."); leaving checks the file and lists mistakes before closing;
  Enter on `font` opens a searchable list of the built-in and system fonts. `config check`, and a
  fuller `--help`. Pictures up to 256 MB decoded (`image-memory`); a user's session is found through
  the terminal's foreground process, since login(1) stays root.
- **Users may set more:** `font`, `fallback-fonts`, `mode`, `display` and `osc52` too; a user's font is
  read with their own file rights. The user's menu lists every setting, greys out the administrator's
  and `S` runs it again under sudo for the system's. Console fonts shipped as `.psf.gz` load. The key
  help is colored by modifier unless `NO_COLOR` is set. A television (over 600 mm tall) gets a size by
  resolution, 24 at 1080p.
- **Per-user settings:** `~/.config/dkconsole/config.toml` overrides the system's while that user is
  logged in, for the look-and-feel settings only, read with the user's rights; `locked` lets the
  administrator take more away. `config set/reset/list/get/tui --user`, and the menu does it for a
  non-root user.
- **Key help:** Shift+F1 shows the console's keys in a box; any key closes it. `{help}` in the
  status bar templates adds a reminder.

- `zig build` installs dinit services `dktty1` to `dktty9` and systemd units `dktty1.service`
  to `dktty9.service` (`-Ddinit-dir`, `-Dsystemd-dir`). None is enabled; the distribution picks the VTs.
- The old dinit example `dkconsole@` could not be loaded: dinit looks for the file named for the
  part before the `@`. It is replaced by `dktty1` to `dktty9`, which depend on `loginready` like the
  agetty services.
- systemd unit: no start limit (the console has its own), `Before=getty.target`, waits for udev.

## 0.3.1

DKConsole is now under **GPL-2.0-or-later**. Releases up to 0.3.0 were published under the MIT
License. No other changes: apart from the license lines and the version number, the code is the
same as 0.3.0.

## 0.3.0

Fixes from an adversarial review of 0.2.0. Uses DKTermCore (dkterm) 0.2.1 and toml-zig 0.3.0.
toml-zig 0.3.0 refuses some config input accepted before, such as a float too large for 64 bits,
and lays a saved file out a little differently (dotted keys stay dotted). A file it refuses is
left alone and reported, as above.

### Behaviour changes
- **`osc52` is off by default.** Programs can no longer set the paste buffer unless you set
  `osc52 = true`.
- `colors` is now `color-scheme`; the old name still works. `cursor-style` is new.
- A config file that cannot be read is no longer treated as empty: `config set` and `reset`
  refuse to change it, and a running console keeps its settings.
- `fallback` must start with an absolute path.
- Only unclean exits count towards the fallback latch. The record moved from `tty<N>.starts` to
  `tty<N>.state` in `/run/dkconsole`, which only root can now read.
- `scrollback-lines` now takes effect. Before, about 480 lines were kept at 160 columns however
  high it was set, so memory use with long histories is higher than before.
- On a touchpad, touching no longer clicks.

### Security
- Logging out now discards the whole session. The paste buffer survived, so someone at the next
  login prompt could paste what the last user had selected; some screen contents and terminal
  state survived too.
- Terminal output can no longer set the paste buffer by default.
- The terminal parser, which runs as root, now has safety checks in safe builds.

### Lockouts and freezes
- A failed display take could leave a blank VT that could not be switched away from. The
  keyboard stays open; the console retries and then runs the fallback getty.
- Stopping could hang with the VT held. The VT is now restored first.
- A panic now restores the VT.
- A failed or repeatedly ending login now leads to the fallback getty.
- A program could freeze the screen with synchronized output; it now times out after 1 s.
- A hung-up terminal no longer spins the CPU.

### Other fixes
- Large pastes are no longer cut short.
- Memory is freed while running.
- Config writes keep the file's mode, owner and symlink; long output is printed whole.
- A TrueType fallback font no longer replaces the main font. Damaged fonts no longer crash or
  hang the console. Combining marks are drawn when a font has them.
- Caps Lock and Num Lock survive VT switches; no stuck keys after unplugging or lost events;
  keypad-only keyboards, F13-F24 and more keys work; both Shift and Ctrl keys work with the mouse.
- A wrong `display` name falls back to the first connected display.
- `image-memory` takes effect; settings reload even if `/etc/dkconsole` was created later.
- Selections that scroll away during a drag are dropped.
- The log no longer stops at 1 MiB, XTVERSION reports the real version, and smaller fixes.

### Tests
All unit tests now run (14 never did). The QEMU suite rebuilds every time and checks more: it
used to pass with live reload disabled.

Not yet run on real hardware. The touchpad, lock-key, hotplug and multi-monitor changes in
particular have not been tried on any.
