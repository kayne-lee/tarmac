# Tarmac — Agent & Engineering Conventions

## Architecture Rules
- **Stack:** Pure Swift 6 (strict concurrency), AppKit + SwiftUI chrome, `GRDB.swift` (SQLite WAL), `GhosttyKit` (`Lakr233/libghostty-spm`).
- **No Electron / No WKWebView panes / No Rust daemon in v1.0:** Keep `SessionSupervisor` behind a clean Swift `Actor` protocol boundary so an out-of-process helper can be extracted in v1.1 if ever needed.
- **Unmodified Official CLIs Only (100% ToS-Safe):**
  - Interactive Claude Code runs via `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-prompts host --permission-prompt-tool stdio` with `env -u ANTHROPIC_API_KEY` (subscription OAuth).
  - Headless overflow / Console credit harvester injects Keychain `ANTHROPIC_API_KEY` per-process.
  - Codex runs via `codex app-server --stdio` (JSON-RPC 2.0).
  - Never extract, proxy, or spoof vendor OAuth tokens.
- **Read-Only T3 Coexistence:** Never open `~/.t3/userdata/statev2.sqlite` read-write; always `SQLITE_OPEN_READONLY` + `PRAGMA query_only = ON`, short transactions (<10ms), never `immutable=1`.
- **No Black-Box Auto-Routing:** Never silently swap models mid-thread on a warm context; preserve prompt caches with per-process env locks and explicit `HANDOFF.md` phase boundaries.

## Build & Verification
- Build: `swift build`
- Test: `swift test`
- Every PR must be scoped to one issue, use incremental commits, and pass `swift build && swift test` cleanly.
