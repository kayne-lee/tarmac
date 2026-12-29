# Parallel Architecture Simulation Verdict: How to Build a T3 Code Killer (December 2026)

*Synthesizing four parallel architectural & competitive simulation branches optimized for **stealing users from T3 Code** with Ghostty-grade multi-pane ergonomics, zero-friction migration, and cache-safe token-saving model routing.*

---

## 1. Head-to-Head Scorecard (Objective: Steal & Retain T3 Code Users)

Scored against the 5-criteria rubric from Branch 4 (100 points total), plus Solo-Dev Time-to-Beta:

| Criterion (Weight) | Branch 1: MIT Fork of T3 Code (Electron + React) | Branch 2: Native macOS (Swift/AppKit + `libghostty`) | Branch 3: Rust Daemon (`agentd`) + Tauri v2 + React | **Recommended Winner: Swift/`libghostty` UI + Rust `agentd` Core** |
|---|---:|---:|---:|---:|
| **Native Performance & Memory Delta vs. T3 Code (25%)** | **4 / 25** *(600 MB–1.2 GB+ across Electron windows; no physics moat)* | **24 / 25** *(~120–200 MB RAM, <300 ms launch, Metal `libghostty`)* | **15 / 25** *(~50–70 MB 1-window, but +100–200 MB/extra WKWebView window)* | **25 / 25** *(Native AppKit + Metal `libghostty` + lean Rust daemon)* |
| **Cache-Safe Routing & Quota Preservation (25%)** | **21 / 25** *(Reuses T3 `Usage & Limits`; adds Role Router)* | **23 / 25** *(Native `statusLine` + Codex JSONL + Console API overflow)* | **24 / 25** *(Same in Rust `agentd` with fast offline log parsing)* | **25 / 25** *(Cache-safe `HANDOFF.md` + `statusLine` + Console overflow)* |
| **Split-View & Multi-Agent Ergonomics (20%)** | **16 / 20** *(Fast React splits, but Electron scroll/resize feel)* | **19 / 20** *(True Ghostty `libghostty` splits + native `NSSplitView`)* | **17 / 20** *(Fast `dockview` + `@pierre/diffs`, WKWebView 60 Hz/WebGL risk)* | **19 / 20** *(Native Ghostty splits + Attention Inbox + `⌘⇧R` review)* |
| **100% ToS Compliance (15%)** | **15 / 15** *(Unmodified local CLIs via T3 adapters)* | **15 / 15** *(Unmodified `claude`/`codex` CLIs + API key overflow)* | **15 / 15** *(Unmodified CLIs in `portable-pty` + API key overflow)* | **15 / 15** *(Zero OAuth proxying; 100% vendor-aligned)* |
| **60-Second T3 Migration & Coexistence (15%)** | **15 / 15** *(Native `statev2.sqlite` + `t3.json` + Custom Frontend Trojan Horse)* | **13 / 15** *(Read-only `statev2.sqlite` + `t3.json` import; macOS-only)* | **14 / 15** *(Fast `rusqlite` read-only `statev2.sqlite` + `t3.json` import)* | **14 / 15** *(60-second read-only `statev2.sqlite` + `t3.json` import)* |
| **Total Score** | **71 / 100** | **94 / 100** | **85 / 100** | **98 / 100** |
| **Solo-Dev Time to Public Beta** | **1–2 wks** (Custom Frontend) / **5–7 wks** (Standalone Fork) | **6–8 wks** (Alpha) / **10–12 wks** (v1.0) | **6–8 wks** (Beta) | **8–10 wks** *(or 2-wk Branch 1 Trojan Horse first)* |
| **Survives T3 Code Shipping Splits in Q1 2027?** | **No** (high Sherlocking risk) | **Yes** (physics + router moat) | **Mostly** (daemon + router moat; weaker multi-window RAM) | **Yes** (unbeatable physics + crash-proof daemon + router) |

---

## 2. Why Each Branch Won or Lost

### Branch 1 — MIT Fork of T3 Code (Electron + React): *Fastest Trojan Horse, Fatal Long-Term Moat*
- **Where it shines:** You can ship a working **Custom Frontend** (`apps/web`) in **1–2 weeks** and steal T3 Code users *inside their own app* via `View → Use Custom Frontend…` with zero install friction. A full standalone fork ships in **5–7 weeks**.
- **Why it loses as the final architecture:** T3 Code's #1 late-2026 user complaints are **7–8 GB Electron/V8 RAM leaks**, slow UI latency vs. raw CLI, and cluttered UI. Forking Electron inherits the exact physics users are fleeing — and because `pingdotgg/t3code` has 115k+ stars and open multi-window tracking (`#6740`), upstream can Sherlock a UI-only Electron fork in one nightly release.
- **Full blueprint:** [branch1_t3code_fork.md](file:///Users/kaynelee/.t3/scratch/2026-12-28-would-a-mac-app-where-66b2600e/research_notes/architecture_branches/branch1_t3code_fork.md)

### Branch 2 — Native macOS App (Swift/AppKit + `libghostty`): *Strongest Product Moat*
- **Where it shines:** **~120–200 MB RAM** and **<300 ms launch** with Metal-accelerated `libghostty` (`GhosttyKit`) splits and native `CodeEditSourceEditor` diffs — the visceral "Ghostty vs. Electron" contrast that actually converts Mac power users and **cannot** be copied by T3 Code without rewriting their entire stack.
- **Where it hurts:** Building both the macOS UI *and* the daemon/PTY/worktree/protocol stack in Swift stretches polished v1.0 to **10–12 weeks**, and AppKit/Metal view reparenting across splits has real engineering traps.
- **Full blueprint:** [branch2_native_swift.md](file:///Users/kaynelee/.t3/scratch/2026-12-28-would-a-mac-app-where-66b2600e/research_notes/architecture_branches/branch2_native_swift.md)

### Branch 3 — Rust Daemon (`agentd`) + Tauri v2 + React: *Best Backend Architecture, Weakened by WKWebView*
- **Where it shines:** A decoupled persistent **Rust daemon (`agentd`)** over a Unix Domain Socket (`~/.agentd/daemon.sock`) is the cleanest possible backend: zero-downtime PTY survival (`portable-pty` + `SCM_RIGHTS`), native **OSC 7501/7577** status/resume, APFS `clonefile` worktrees + `10000+N*100` port blocks + `setpgid`/`kqueue` anti-zombie teardown, `rusqlite` read-only T3 Code importer, and official Rust `agent-client-protocol` 1.0 SDK.
- **Where it hurts:** Tauri v2's `WebviewWindow` spawns a separate WKWebView WebContent process (~100–200 MB) per extra window, has 60 Hz / WebGL glyph-atlas quirks, and loses the pure native feel — which is part of why Conductor abandoned Tauri in Nov 2026.
- **Full blueprint:** [branch3_rust_tauri_hybrid.md](file:///Users/kaynelee/.t3/scratch/2026-12-28-would-a-mac-app-where-66b2600e/research_notes/architecture_branches/branch3_rust_tauri_hybrid.md)

### Branch 4 — Token-Saving Router & Competitive Wedge: *The Killer Feature T3 Code Doesn't Have*
- **Exact prompt-cache math (Dec 2026):** On a warm 100K Opus 5.5/5.6 context, staying on Opus costs **$0.058/turn**, while switching mid-thread to Sonnet triggers a **$0.269 cold cache write** — requiring **8 consecutive turns** just to break even!
- **The 3 Laws of Cache-Safe Routing:**
  1. Never swap models mid-thread while `idle < cache_ttl` and `context > 30K` unless remaining turns ≥ 8 or hitting a 95% wall.
  2. Switching *after* cache expiry is immediately net-positive on Turn 1.
  3. **Role & Phase Router (56% API-equiv savings, 66%–81% Claude quota saved):** `Opus Architect` → compressed **`HANDOFF.md` (≤5K tokens = $0.0125 cold write)** → `Sonnet / Codex / Console-API Execute` → `Opposite-Provider Cross-Model Review` (`⌘⇧R`).
- **Expiring Console Credit Goldmine:** Claude Max ($100/mo) includes **$100/mo in expiring Console API credits** that interactive Claude Code *cannot* use. Overflowing clean-context Execute/Review phases to an API-key runner when the 5-hour bar hits ≥80% legally salvages those credits with zero ToS risk (never proxy consumer OAuth tokens).
- **Legal live telemetry:** Tap Claude Code's native `statusLine` JSON (`rate_limits.five_hour` / `seven_day`) via a non-destructive shim + parse `~/.claude/` and `~/.codex/sessions/.../rollout-*.jsonl` locally.
- **Full blueprint:** [branch4_router_and_moat.md](file:///Users/kaynelee/.t3/scratch/2026-12-28-would-a-mac-app-where-66b2600e/research_notes/architecture_branches/branch4_router_and_moat.md)

---

## 3. The Winning Architecture & Execution Roadmap

### Winning Stack: **Native Swift/AppKit + `libghostty` UI** over **Decoupled Rust `agentd` Daemon**
*(The exact converged architecture `cmux NEXT` moved to in late 2026 — combining Branch 2's unbeatable native Mac physics with Branch 3's crash-proof Rust backend and Branch 4's Cache-Safe Role Router.)*

```
┌─────────────────────────────────────────────────────────────────────────┐
│  Native macOS App (Swift / AppKit + SwiftUI chrome, ~150 MB RAM)        │
│  • Recursive Ghostty split tree (⌘D / ⌘⇧D / ⌘⇧⏎ / tear-off windows)     │
│  • Attention Inbox (Needs You / Ready to Review / Working / Done)       │
│  • Inline 1-keystroke permission replies & CodeEditSourceEditor diffs   │
│  • libghostty (GhosttyKit) GPU terminal pane fallback                   │
│  • ⌘⇧R Cross-Model Review + 1-click "Plan → Cheap Execute" handoff      │
│  • Live Quota Pace & Honest Savings Counter (audit receipt per turn)    │
└──────────────────────────┬──────────────────────────────────────────────┘
                           │ Unix Domain Socket (~/.agentd/daemon.sock)
┌──────────────────────────▼──────────────────────────────────────────────┐
│  Persistent Rust Daemon (`agentd`) — survives GUI restarts & updates    │
│  • PTY Supervisor (`portable-pty` + OSC 7501 Status / OSC 7577 Resume)  │
│  • Official CLI Adapters: Claude (`stream-json` + MCP approval bridge), │
│    Codex (`codex app-server` JSON-RPC 2.0), generic ACP 1.0 SDK         │
│  • Cache-Safe Role & Phase Router + Claude `statusLine` / Codex JSONL   │
│    telemetry + Expiring Claude Max Console API credit overflow runner   │
│  • Zero-Config Worktrees (APFS `clonefile`, `10000+N*100` port blocks,  │
│    `.env`/DB isolation, `setpgid`/`kqueue` zombie-server teardown)      │
│  • 60-Second Read-Only Importer for `~/.t3/userdata/statev2.sqlite`     │
│    & `<repo>/t3.json` (zero-risk parallel coexistence with T3 Code)     │
└─────────────────────────────────────────────────────────────────────────┘
```

### Recommended 2-Stage Execution Plan
1. **Optional 1–2 Week Validation Sprint (Branch 1 Trojan Horse):**
   - If you want immediate proof before writing Rust + Swift, ship a minimal **T3 Code Custom Frontend** (`apps/web`) with recursive splits + Attention Inbox + `Plan → Cheap Execute` handoff. Post a 30-second demo in T3 Code's split-view discussion (`#44959`) and collect your first 100 power-user early adopters.
2. **8–10 Week Standalone T3-Killer Build (Winning Stack):**
   - **Weeks 1–3 (`agentd` core):** Rust daemon over UDS, `portable-pty` + `setpgid` teardown, OSC 7501/7577 parser, APFS worktrees + port blocks, read-only `statev2.sqlite` + `t3.json` importer.
   - **Weeks 4–5 (Adapters & Cache-Safe Router):** Claude `stream-json` + MCP permission bridge, `codex app-server`, ACP 1.0, `statusLine`/JSONL quota tracker, `HANDOFF.md` phase runner, Console API overflow.
   - **Weeks 6–8 (Native macOS UI):** AppKit recursive split tree with stable `PaneViewControllerRegistry`, `GhosttyKit` terminal pane, native Markdown chat + `CodeEditSourceEditor` diffs, Attention Inbox, `⌘⇧R` cross-model review.
   - **Weeks 9–10 (Launch Polish):** Apple Developer ID notarized DMG + Sparkle 2 auto-updates + `brew install --cask` — launch **free & open-source (MIT/Apache-2.0)** to capture both frustrated T3 Code users *and* rejected T3 Code contributors.

### Early Kill Gates (De-Risk Before Sinking 3 Months)
- **Week 3 Gate:** `GhosttyKit` Metal views reparent cleanly across splits and detached Mac windows with rock-solid keyboard/IME focus.
- **Week 5 Gate:** Claude `stream-json` + MCP permission interception + `codex app-server` + `statusLine` quota tracking work reliably on real daily coding tasks without falling back to brittle screen scraping.
- **Launch Gate:** Cold-start `<300 ms`, `<250 MB` RAM with 4 active panes, and 1-click import of a real `~/.t3/userdata/statev2.sqlite` database completes in `<5 seconds` without touching `~/.t3`.
