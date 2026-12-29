# Tarmac

**A native Swift 6 + `libghostty` macOS cockpit for running parallel Claude Code and Codex agents — without Electron bloat, port collisions, or burning frontier quota on routine work.**

> **Status:** Active early development (Week 1). Free & MIT open-source.

## Why Tarmac?
- **Native macOS Physics:** Pure Swift 6 + AppKit + Metal-accelerated `libghostty` (`GhosttyKit`). Targets **<200 MB RAM** and **<300 ms** cold start (vs. multi-GB Electron wrappers).
- **Attention Inbox First:** `Needs You / Ready to Review / Working / Done` with 1-keystroke inline `[Allow]`/`[Deny]` approvals (`⌘⇧U` jump to next blocked session).
- **Bounded Splits + `⌘T` Escape Hatch:** Focus on 1–2 panes by default; Ghostty shortcuts (`⌘D`, `⌘⇧D`, `⌘⇧⏎` zoom, ≥450pt min-width guardrail) + true `⌘N` multi-window + `⌘T` in-place `libghostty` worktree terminal.
- **Zero-Config Worktree Sandbox:** Instant APFS `clonefile(2)` dependency cloning (`node_modules` / `target` / `.venv`), deterministic `PORT_BASE` blocks, `POSIX_SPAWN_SETPGROUP` + `libproc` zombie-server reaping, and `t3.json` compatibility.
- **Cache-Safe Quota Stretching:** No opaque "Auto" router that thrashes prompt caches. Instead: per-process `/effort` & Haiku subagent isolation (`<100K` guard), 1-click `Plan → HANDOFF.md → Execute → ⌘⇧R Cross-Review`, live `rate_limit_event` quota HUD, and opt-in harvesting of Claude Max's expiring $100/mo Console API credits via headless `claude -p`.
- **60-Second T3 Code Coexistence:** Non-destructive, read-only import of `~/.t3/userdata/statev2.sqlite` and `<repo>/t3.json`.

## Architecture & Research
All pre-build architecture research, feature validation, and implementation simulations live in [`docs/research/`](docs/research/):
- [`implementation-simulation-winner.md`](docs/research/implementation-simulation-winner.md) — Why All-Swift 6 + `GhosttyKit` + `GRDB.swift` beat Electron forks, Rust daemons, Companion wedges, and PTY-projection.
- [`feature-validation-verdict.md`](docs/research/feature-validation-verdict.md) — Build / Modify / Cut decisions across every core feature.
- [`branch2_all_swift_monolith.md`](docs/research/branch2_all_swift_monolith.md) — Full Swift 6 technical blueprint.
- [`parallel-ai-coding-workflows-2026.md`](docs/research/parallel-ai-coding-workflows-2026.md) — Empirical research on parallel coding workflows.

## Requirements
- macOS 15+ (Apple Silicon)
- Xcode 26+ / Swift 6.2+
- Local `claude` (Claude Code) and/or `codex` (Codex CLI) installed and logged in

## License
MIT — see [LICENSE](LICENSE).
