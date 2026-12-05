# Provenance

This is the copy of `third_party/zigimg` that util-terminal carries (see PROVENANCE.util-terminal.md
beside this file), copied here on 2026-12-05 without changes. It is upstream zigimg with the
hardening patches of dkde (README.dkde.md).

dkconsole only decodes PNG with it, for the kitty graphics protocol (`f=100`), and does so through
`src/imgdecode.zig`, which is util-terminal's `src/media/image/decode.zig` (same author and
licence): an allowlist of formats, a size check on the header before anything is allocated, and the
decoding in a forked child so that a damaged picture cannot end the console.
