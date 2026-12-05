# Provenance

This directory is a copy of `third_party/zigimg` from the dkde project (commit d7f9ab03,
copied 2026-12-05), which itself vendors https://github.com/zigimg/zigimg at commit
083d0304840a3f5fd547c2e2005148a18886c401 (MIT, see LICENSE) with the hardening patches listed in
`README.dkde.md`. Upstream does not contain those patches. No further changes were made here.

Known risk (recorded in dkde's bug notes, PARSE-014 and R2-IMG-001): zigimg can still panic on
some damaged files. util-terminal therefore only hands it the formats on the allowlist in
`src/media/image/decode.zig`, after a header size check.
