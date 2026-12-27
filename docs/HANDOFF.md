# Handoff, 2026-12-26

Where dkconsole stands, what is not finished, and how to work on it. Written for whoever (person or AI) picks
this up. Read `ai/AGENTS.md` (engineering standards) and `ai/DOCUMENTATION.md` first: the docs are changed with
the code, and a significant design is explained and agreed before it is built.

## Start here (v0.7.1 released 2026-12-26)

**0.7.1** is out: https://github.com/BearzRobotics/dkconsole/releases/tag/v0.7.1, a release of fixes after 0.7.0
(https://github.com/BearzRobotics/dkconsole/releases/tag/v0.7.0, tag on `3b299a2`). `master` holds it, tagged
`v0.7.1`, plus the PKGBUILD commit for it. Each release has the source tarball, the vendored tarball
(`zig build --system zig-pkg`), a static x86_64 musl binary and `SHA256SUMS`.

0.7.1 came from a release audit of `v0.6.0..HEAD` (a code review, the build and test matrix, and a check that
every setting is in the manual page, the example config and the menu help). The review's findings were all
fixed except one: `Camera.write` in `src/webcam.zig` counts a short write of a frame as success. Nobody has
checked whether v4l2loopback ever accepts part of a frame, so it was left alone.

The 0.7.0 work was done on the `separate-screens` branch (the rc tags `v0.7.0-rc7` to `rc12` are on it). It is
merged into `master`; the branch is only history now. A change that is not yet released goes in `CHANGELOG.md`
under "Unreleased".

What 0.7.0 added to what 0.6.0 had, besides the multi-monitor work (see `CHANGELOG.md`, rc by rc):

- **Colour schemes from files.** `color-scheme` is any built-in name (16, from dkterm 0.5.0) or `NAME.toml` in
  `~/.config/dkterm/schemes`, `/etc/dkterm/schemes` or `/usr/share/dkterm/schemes`. `src/userscheme.zig` looks a
  name up (user file read with the user's rights, then the system directories, then the built-in table);
  `console.zig` watches the directories with inotify, so a changed file applies at once. `linux` is the default.
- **`user-settings = false`** (administrator's): nothing of a user's is read.
- **`minimal`** (administrator's, on by default): before a login (`session_known` false) the console uses the
  built-in font and schemes and no picture, because that part of the console runs as root before anyone has
  proved who they are. The issue file still loads. `minimal = false` restores the old behaviour.
- **Log lines** for VT switch requests, the release signal and its acknowledgement (info level).
- The administrator's font is read in a child process with a 3 second limit (`sys.readFileGuarded`), as a
  user's already was. Background pictures were already read in a child (`src/wallpaper.zig`).

## Not finished, or not known

- **The VT-switch lockup is not explained.** On the author's Ubuntu desktop, with dkconsole on tty2-9, switching
  stopped working once; it came back after logging in as root and running `chvt 2`. The code review found no
  defect and the symptom fits a pending switch that one VT never acknowledged. The log lines above exist so the
  next occurrence can be diagnosed: look for a `release requested` with no `release acknowledged` after it.
- **dkde-term was told** about dkterm 0.5.0 and `termcore.schemefiles` by message on 2026-12-26. It still had its
  own list of extra schemes in `src/term/schemes.zig` and can drop it; whether it has is for the dkde session
  to say.
- **Not tested on a screen:** several monitors with the 0.7.x scheme and `minimal` changes, and the 0.7.1 fixes
  to the separate-screens code (the lend failure, the 300 ms wait, the log following a rotation) and to
  `webcam-load-module` (modprobe in the background); a user's scheme
  directory that hangs (the probe in `watchSchemes` was written from the code and tested only for the ordinary
  cases); the static musl binary as an installed `/usr/bin/dkconsole`.
- **The PKGBUILD** is for the vendored tarball and is not published to the AUR. For a release: set `pkgver`,
  upload the vendored tarball, then set `sha256sums` (`updpkgsums`). Wuffs's licence is read from a hashed
  directory name in `zig-pkg/`; check that name when dependencies change.
- **A tty12 session shows the real default**, `linux`. The test config sets no scheme; a purple one is installed
  to try with `scripts/tty12-test set color-scheme dkconsole-test-system`.
- The scheme tests leave their directories (`/tmp/dkconsole-userscheme-<pid>-*`) behind; they are named with the
  process id and the test fails if one is already there.

## Building and testing

- `zig build` is a **Debug** build, 84 MB and far too slow for a real screen (a first draw of 1.4 s at 1920x1080).
  Anything shown on a display should be `zig build -Doptimize=ReleaseSafe --prefix zig-out-safe`.
- `zig build test`. Zig prints "failed command ... --listen=-" even when no test fails; run the test binary it
  names (`.zig-cache/o/<hash>/test`) to read the real count. At the 0.7.1 release: 293 passed, 8 skipped, 0 failed.
- The release build is static musl: `zig build -Dtarget=x86_64-linux-musl -Dcpu=baseline -Doptimize=ReleaseSafe`.
- On the author's machine the system Zig cannot compile code that links C (a `StaticElfFile` bug); a patched Zig
  is built in `/home/dakota/git/zig/build-r20/stage3/bin/zig`. Use it until the system one is fixed.
- A package hash is a content hash. A stale entry in `~/.cache/zig/p/` (from an earlier local `zig fetch`) gives
  a false "hash mismatch"; delete that entry and fetch again.

## Trying it on a real machine

`sudo scripts/tty12-test start` runs a throwaway dkconsole on tty12 with its own config (`/run/dkconsole-test`),
a scheme file of the system's and one of the user's, a picture, and an issue file that shows every `\e{colour}`
name and some raw escapes, so the colours can be checked by eye (done on real hardware 2026-12-26: all drew
correctly). Keep a getty or SSH open on another VT.
`stop`, `status`, `log` and `set KEY VALUE` do what they say. The session's own `dkconsole config ...` edits the
real `/etc/dkconsole/config.toml`, not the test config (the login environment has no `DKCONSOLE_CONFIG`); use
`sudo scripts/tty12-test set` instead. See `docs/HARDWARE-TESTING.md`.

## Releasing

1. Work on a branch; `CHANGELOG.md` "Unreleased" says what changed.
2. Set `.version` in `build.zig.zon`, the heading in `CHANGELOG.md`, and the status line in `README.md`.
3. Merge into `master`, tag `vX.Y.Z` (annotated), push both.
4. `git archive --prefix=dkconsole-X.Y.Z/ vX.Y.Z | gzip -n` gives the source tarball. Unpack it, run
   `zig build --fetch` in it, check it builds with `--system zig-pkg`, and pack it again as the vendored one.
   Build the musl binary from that tree. `sha256sum` the three files into `SHA256SUMS`.
5. `gh release create vX.Y.Z` with the four files and the notes; download them again and check the sums.
6. Update `packaging/arch/PKGBUILD` (`pkgver`, `sha256sums`).

Pushing to GitHub from the author's shell needs the desktop's keyring; see the author for the current way.

## Rules that came out of this work

- A path the administrator or a user names may lead to a drive that hangs, not only one that fails. Read it in a
  child with a deadline (`sys.readFileAs`, `sys.readFileGuarded`, `src/wallpaper.zig`), and do not hand the path
  to `inotify_add_watch` or `open` in the console process until something has answered for it.
- The console runs as root before a login. What it reads before then is the administrator's choice, and
  `minimal` is how that is kept to the built-in font, schemes and no picture.
- Do not guess a Zig API; check the standard library the project builds against (0.17.1).
