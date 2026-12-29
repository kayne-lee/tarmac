# Implementation Simulation Verdict: Comparing 4 Strategies for the Validated T3-Code-Killer (December 2026)

*Head-to-head adversarial scoring of four independent implementation simulations against the validated feature scope (Zero-Config Worktree Sandbox, Attention Inbox with inline approvals, Bounded Splits + `⌘N` Multi-Window + `⌘T` `libghostty`, Cache-Safe Quota Stretching C+B+D, and 60s Read-Only `statev2.sqlite` Import).*

---

## 1. Head-to-Head Comparison Matrix

| Criterion (Weight) | Branch 1: Chat-First Swift + Rust `agentd` | **Branch 2: All-Swift 6 Monolith (WINNER)** | Branch 3: Companion Wedge ("Wrap T3 First") | Branch 4: PTY-First Chat Projection |
|---|---:|---:|---:|---:|
| **Time-to-Daily-Drive & Beta (25)** | **14 / 25** *(15 wks solo; 3 toolchains: Swift + Rust + Zig)* | **24 / 25** *(6 wks Beta, 7–8 wks v1.0; single Swift 6 toolchain)* | **19 / 25** *(3 wks companion, but 15 wks to full native v1)* | **16 / 25** *(8 wks alpha / 12 wks beta, 2 engineers)* |
| **UX Quality & T3 Switcher Conversion (25)** | **22 / 25** *(Token-by-token streaming + reliable inline approvals)* | **23 / 25** *(Same structured streaming + fastest path to polish)* | **11 / 25** *(0% routine approvals on default T3 Full Access; Codex locked)* | **19 / 25** *(Instant `<16ms` `⌘T`, but mid-block VT tail seam & 2–3% paste races)* |
| **Reliability & Engineering Risk (20)** | **16 / 20** *(Crash-proof daemon, but UDS/IPC/relay/version-skew complexity)* | **17 / 20** *(Zero IPC skew; docked for single-process crash blast radius)* | **11 / 20** *(Hook races, writer locks, schema drift across 190 T3 migrations)* | **14 / 20** *(JSONL fails mid-turn streaming; TUI chrome-stripper & modal fragility)* |
| **Mac Physics & Resource Footprint (15)** | **14 / 15** *(~80–150 MB RAM, Metal `libghostty` via `agentd-attach`)* | **15 / 15** *(~150 MB RAM, `<300ms` launch, zero `SMAppService` BTM nags)* | **13 / 15** *(~45–80 MB companion, `<250 MB` native v1)* | **14 / 15** *(Native Metal + `libghostty-vt`)* |
| **Scope Discipline & Maintainability (15)** | **11 / 15** *(Rust + Swift + Zig + UDS codegen tax)* | **13 / 15** *(One language/profiler; macOS-only ceiling)* | **7 / 15** *(Severe two-product trap; half of companion is throwaway)* | **12 / 15** *(Ongoing TUI chrome & hook schema chase)* |
| **Total Score** | **77 / 100** *(self: 81)* | **92 / 100** *(self: 89)* | **61 / 100** *(self: 61)* | **75 / 100** *(self: 81)* |
| **Verdict** | **Defer daemon to v1.1+** | **BUILD THIS (v1.0 Winner)** | **CUT** | **Cherry-pick API-key split only** |

---

## 2. What Each Simulation Actually Proved (Make-or-Break Technical Findings)

1. **Branch 3 (Companion Wedge) — ELIMINATED:**
   - Live inspection of `pingdotgg/t3code` source proved T3 defaults new threads to `Full access` (`bypassPermissions`), so `PermissionRequest` hooks **never fire** for routine Bash/Edit calls — the headline "approve T3 agents from a native Inbox" would be empty out of the box.
   - Codex approvals are client-locked to T3's `app-server` (categorically impossible externally).
   - "Moving" a live session hits Codex's hard writer lock (`already has an active writer`) and Claude `--resume`'s silent transcript interleaving; T3 has no public `t3 thread stop` CLI.
   - Full blueprint: [branch3_companion_trojan_wedge.md](file:///Users/kaynelee/.t3/scratch/2026-12-28-would-a-mac-app-where-66b2600e/research_notes/implementation_simulations/branch3_companion_trojan_wedge.md)

2. **Branch 4 (PTY-First Chat Projection) — REJECTED FOR PRIMARY UI:**
   - Pure JSONL **failed** mid-turn streaming: Claude Code flushes `~/.claude/projects/.../*.jsonl` only on completed blocks (`content_block_stop`), and Codex never writes `item/*/delta` to rollout JSONL at all.
   - Fixing the 15–30s frozen UI requires projecting a 15 Hz `libghostty-vt` screen tail with a TUI chrome stripper, while sending prompts into a live PTY carries permanent ~2–3% bracketed-paste / modal-collision fragility.
   - **Worth stealing:** Clean `env -u ANTHROPIC_API_KEY` (subscription) vs. per-process Keychain `ANTHROPIC_API_KEY` (`claude -p` Console credit harvester) isolation.
   - Full blueprint: [branch4_pty_first_projection.md](file:///Users/kaynelee/.t3/scratch/2026-12-28-would-a-mac-app-where-66b2600e/research_notes/implementation_simulations/branch4_pty_first_projection.md)

3. **Branch 1 (Chat-First Swift + Rust `agentd`) — OVER-ENGINEERED FOR DAY 1:**
   - Verified that `GhosttyKit.xcframework` does **not** accept external PTY FDs via `SCM_RIGHTS` (requires a bundled `agentd-attach` UDS relay), and both `SMAppService` (Sequoia/Tahoe BTM nags) and live `SCM_RIGHTS` daemon handoff (XNU reparents children to PID 1, breaking `waitpid()`) should be rejected in v1.
   - Running 3 toolchains (Swift + Rust + pinned Zig) + UDS IPC codegen stretches solo-dev delivery to **~15 weeks** (12–20w) — nearly double Branch 2.
   - Full blueprint: [branch1_chat_first_rust_daemon.md](file:///Users/kaynelee/.t3/scratch/2026-12-28-would-a-mac-app-where-66b2600e/research_notes/implementation_simulations/branch1_chat_first_rust_daemon.md)

4. **Branch 2 (All-Swift 6 Monolith + Minimal Survival) — CLEAR WINNER:**
   - Every required OS primitive is native in Swift 6 on macOS: `Darwin.clonefile(2)`, `swift-subprocess` (`POSIX_SPAWN_SETPGROUP`), `libproc`, `kqueue`, `GRDB.swift` (SQLite WAL + `ValueObservation` + read-only `statev2.sqlite` import), and `GhosttyKit.xcframework`.
   - Structured CLI protocols — **Claude Code** (`--input-format stream-json --output-format stream-json --permission-prompt-tool stdio`) and **Codex CLI** (`codex app-server` JSON-RPC 2.0) — give token-by-token streaming, 99.99% composer reliability, and zero-keystroke `[Allow]`/`[Deny]` without any PTY screen scraping.
   - Sparkle 2's `updater(_:shouldPostponeRelaunchForUpdate:untilInvoking:)` drains active turns to clean turn boundaries before swapping binaries (zero lost work on updates, zero `SMAppService` alerts, zero daemon version skew), while rare GUI crashes recover via disk-backed `--resume` / `thread/resume` + `GRDB` PGID reaping.
   - Ships **Public Beta in 6 weeks** and **Polished v1.0 in 7–8 weeks** solo.
   - Full blueprint: [branch2_all_swift_monolith.md](file:///Users/kaynelee/.t3/scratch/2026-12-28-would-a-mac-app-where-66b2600e/research_notes/implementation_simulations/branch2_all_swift_monolith.md)

---

## 3. Winning Implementation Plan (Branch 2 + 2 Surgical Upgrades)

Take **Branch 2 (All-Swift 6 Monolith)** as the v1.0 foundation and fold in the two best technical refinements from Branches 1 & 4:

1. **Structured Chat + Dual `⌘T` / `⌘⇧T` Terminal Escape Hatch (Branch 2 + Branch 1):**
   - Primary Chat/Inbox runs over Claude `stream-json` + Codex `app-server` (pixel-clean streaming, zero paste bugs, deterministic inline approvals).
   - **`⌘T`** flips the pane in-place to a live `GhosttyKit` (`libghostty`) companion worktree `zsh` shell sharing the exact `PORT_BASE` and env vars.
   - **`⌘⇧T`** cleanly hands off at a turn boundary to `claude --resume <id>` / `codex resume <id>` inside `libghostty` when you need `/login` or an interactive TUI picker.
2. **Strict Subscription vs. Expiring $100 Console API Credit Isolation (Branch 4):**
   - Interactive Claude sessions launch with `env -u ANTHROPIC_API_KEY` (strictly Claude Max OAuth).
   - Overflow / `⌘⇧R` Cross-Model Review / `HANDOFF.md` Execute tasks inject Keychain `ANTHROPIC_API_KEY` per-process into headless `claude -p --output-format stream-json` so you legally harvest Claude Max's expiring $100/mo Console credits.
3. **Clean v1.1 Daemon Escape Hatch:**
   - Keep `SessionSupervisor` behind a strict Swift `Actor` protocol boundary from Day 1. If post-launch crash telemetry ever exceeds 0.5% or users demand `⌘Q`-surviving dev servers, extract `SessionSupervisor` into an out-of-process helper in v1.1 without rewriting the UI.

### 8-Week Solo-Dev Build Schedule (Branch 2 Winner)
- **Week 1:** Swift 6 workspace + `GRDB.swift` WAL store + APFS `Darwin.clonefile(2)` Worktree Sandbox + `PORT_BASE` allocator + `POSIX_SPAWN_SETPGROUP`/`libproc` zombie reaper + `t3.json` runner.
- **Week 2:** Claude `stream-json` + `--permission-prompt-tool stdio` driver + per-process `CLAUDE_CODE_EFFORT_LEVEL` / `<100K` Haiku subagent isolation + Attention Inbox (`Needs You / Ready to Review / Working / Done`, inline `[Allow]`/`[Deny]`, `⌘⇧U`).
- **Week 3:** Codex `app-server` JSON-RPC 2.0 driver + Claude `statusLine` / Codex rollout JSONL quota & cache-hit HUD.
- **Week 4 (Dogfood Alpha):** `GhosttyKit` (`⌘T` worktree shell + `⌘⇧T` `--resume` handoff) + `CodeEditSourceEditor` diffs + AppKit streaming chat polish.
- **Week 5:** Bounded binary splits (`⌘D` / `⌘⇧D` / `⌘⇧⏎`, hard ≥450pt min-width guardrail) + native `⌘N` multi-window on shared `GRDB` `ValueObservation` store.
- **Week 6 (Public Beta):** 1-click `Plan → HANDOFF.md → Execute → ⌘⇧R Cross-Review` + 80% quota handoff banner + Keychain `ANTHROPIC_API_KEY` $100 Console credit harvester + 60s read-only `statev2.sqlite` T3 importer.
- **Weeks 7–8 (Polished v1.0):** Thin file-synced role picker (`.claude/agents/*.md`, `.codex/agents/*.toml`, `AGENTS.md`) + Sparkle 2 turn-boundary drain updater + notarized DMG + `brew install --cask` launch.
