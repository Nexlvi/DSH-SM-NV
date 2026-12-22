# Third-party notices

DSH-SM-NV is MIT-licensed. It includes or adapts the following MIT-licensed work:

## dsh-cvc — PowerShell desktop-control engine

- Files: `engine/scripts/*.ps1` (vendored copies with local patches recorded in `docs/research/vendored-patches.md`)
- Upstream: `@nexlvi/dsh-cvc`
- Copyright (c) 2026 Nexlvi
- License: MIT (same license text as `LICENSE`)

## @copylee/dsh-computer-use

- Files: `engine/skills/*.md`; UX ideas including the control overlay and Esc pause
- Upstream: https://github.com/copylee711/dsh-computer-use (package `@copylee/dsh-computer-use`)
- Copyright (c) 2026 Copy
- License: MIT (same license text as `LICENSE`)

## Codex desktop behavior notes

`docs/CODEX-REVERSE.md` documents observable interaction behavior of the locally installed Codex desktop app (`cua_repl` / `@oai/cua`). No Codex proprietary source code is copied or redistributed; the implementation in `lib/` is an independent adaptation of the observation-contract ideas.
