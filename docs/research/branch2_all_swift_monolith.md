# Branch 2 Implementation Simulation: All-Swift 6 Monolith + Minimal Process Survival

**Simulation Objective:** Stress-test whether a decoupled Rust `agentd` daemon (Branch 1) is unnecessary Day-1 overhead for a solo macOS developer shipping the validated T3-Code-killer scope—and determine the exact engineering trade-offs of an **All-Swift 6 Monolith** paired with minimal process survival.

**Target Scope (Validated Feature Set):**
1. **Zero-Config Worktree Sandbox:** APFS `clonefile(2)`, deterministic `PORT_BASE`, `setpgid`/`libproc` zombie reaper, `t3.json` compatibility.
2. **Attention Inbox:** `Needs You / Ready to Review / Working / Done` + inline 1-keystroke `[Allow]` / `[Deny]` + `⌘⇧U` jump-to-next-urgent.
3. **Bounded Splits & Native Ergonomics:** `⌘D` / `⌘⇧D` / `⌘⇧⏎` (≥450pt minimum pane width), `⌘N` multi-window, `⌘T` `libghostty` (`GhosttyKit`) GPU terminal toggle.
4. **Cache-Safe Quota Stretching:** Per-process environment locks, `<100K` Haiku guard, 1-click `Plan → HANDOFF.md → Execute → ⌘⇧R Cross-Review`, 80% 5-hour bar overflow + Claude Max $100 expiring Console API credit harvester.
5. **60-Second Migration:** Read-only `~/.t3/userdata/statev2.sqlite` + `<repo>/t3.json` importer.

---

## 1. Executive Verdict: Is Rust `agentd` Unnecessary Overhead on Day 1?

**Short Answer: Yes for shipping a macOS-only v1.0 in 6–7 weeks; No if you need crash-immune long-running PTYs, remote SSH hosts, or Linux/Windows portability within 12 months.**

The late-2026 discovery that **both** flagship coding CLIs now expose structured, bidirectional `stdio` protocols—**Claude Code** via `--input-format stream-json --output-format stream-json --permission-prompt-tool stdio` and **OpenAI Codex CLI** via `codex app-server` JSON-RPC 2.0—fundamentally weakens the original argument for a heavy Rust PTY-multiplexing daemon on Day 1:

1. **You do not need a Rust PTY multiplexer to power the Attention Inbox.** Inline `[Allow]`/`[Deny]` approvals flow over structured JSON pipes (`--permission-prompt-tool stdio` and `item/commandExecution/requestApproval` / `item/fileChange/requestApproval`), not fragile ANSI screen scraping.
2. **Both CLIs persist append-only JSONL transcripts to disk automatically** (`~/.claude/projects/<slug>/<session-id>.jsonl` and `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`), making `claude --resume` and `codex app-server` `thread/resume` first-class recovery primitives.
3. **Every Darwin primitive required by the sandbox is already natively importable in Swift 6:** `Darwin.clonefile(2)`, `Darwin.setpgid`, `libproc` (`proc_listchildpids`), `kqueue`/`DispatchSource` process monitoring, `GRDB.swift` (SQLite WAL), and `GhosttyKit` (`libghostty.xcframework`).

Cutting Rust `agentd` eliminates **~2,800–4,200 LOC of IPC glue** (UDS framing, daemon lifecycle/lockfiles, reconnection replay buffers, Rust↔Swift type duplication/codegen, and dual `cargo` + `xcodebuild` CI pipelines), saving a solo developer **2.5 to 3.5 weeks to Public Beta**.

However, the stress-test exposes **one hard architectural cost**: in a pure monolith, an unexpected GUI crash (`SIGSEGV` in AppKit or a `libghostty` Metal callback) kills in-flight tool executions and `⌘T` dev servers. Attempting to patch around that with a persistent Swift `SMAppService` LaunchAgent (`agent-helper`) **re-invents ~70% of `agentd` in Swift** while inheriting macOS Sequoia/Tahoe's mandatory *"Background Items Added"* permission prompt and Sparkle 2 binary-swap protocol skew. Therefore, Branch 2 only wins decisively if you embrace **Option (c): Graceful Sparkle Drain + `--resume` / `thread/resume` Reattach** for v1.0 and treat a detached Swift helper as a strictly post-v1.0 escape hatch.

---

## 2. Single-Language Swift 6 Architecture: Replacing Rust `agentd`

### 2.1 Module Graph (Single Xcode / SwiftPM Workspace)

Instead of a two-language polyglot repo (`rust/agentd` + `macos/App` + IPC schema codegen), the entire product compiles as one Swift 6.x workspace with strict concurrency checking (`SWIFT_STRICT_CONCURRENCY = complete`) enabled across all local Swift packages:

```text
Workspace (All-Swift 6.2 + GhosttyKit.xcframework)
├── Packages/
│   ├── CoreDomain        (Sendable value types: Workspace, Worktree, AgentSession, ApprovalRequest, QuotaState)
│   ├── StorageGRDB       (GRDB.swift DatabasePool in WAL mode + ValueObservation + Read-Only T3 Importer)
│   ├── WorktreeSandbox   (Darwin.clonefile, git worktree, PORT_BASE allocator, t3.json parser, libproc reaper)
│   ├── AgentRuntime      (Swift 6 Actors: ClaudeStreamAdapter, CodexAppServerAdapter, ProcessSupervisor)
│   ├── QuotaRouter       (Cache-Safe 3-Law Evaluator, HANDOFF.md Phase Runner, statusLine/JSONL Watcher, Console API Overflow)
│   └── TerminalGhostty   (GhosttyKit.xcframework wrapper, CAMetalLayer NSView, C-callback @MainActor bridge)
└── App/                  (AppKit NSWindowController + NSSplitViewController + SwiftUI Attention Inbox/Chrome + Sparkle 2)
```

**Why this beats Rust `agentd` on solo-dev ergonomics:**
- **Zero IPC / Serialization Tax:** `AgentRuntime` actors emit strongly typed `Sendable` enums over `AsyncStream<AgentEvent>` directly to `@MainActor` view models and `GRDB` write transactions. No JSON-RPC/MessagePack marshaling across a Unix Domain Socket, no daemon socket auth, no reconnect sequence-number replay logic.
- **Direct Reactive Persistence:** `GRDB.swift`'s `ValueObservation` binds SQLite WAL queries directly to the Attention Inbox (`Needs You / Ready to Review / Working / Done`). When an actor writes a new `ApprovalRequest` row inside `try await dbPool.write { ... }`, every open `⌘N` window updates reactively with zero custom pub/sub bus.
- **Single-Toolchain Debugging:** One Xcode build graph, one `swift test` suite, one Instruments profiling session (Time Profiler + Allocations + Core Animation + Swift Concurrency) covering both UI rendering and backend process orchestration.

### 2.2 Component-by-Component Verification Against Late-2026 Swift 6 Reality

#### A. Zero-Config Worktree Sandbox (`WorktreeSandbox`)
Every low-level macOS systems call needed to match Rust's sandbox performance is directly available via `import Darwin`:

1. **APFS Copy-on-Write (`clonefile(2)`):**
   Calling `Darwin.clonefile(src, dst, 0)` clones multi-gigabyte `node_modules/`, `.venv/`, or `.next/cache` directories in single-digit milliseconds with zero extra disk block allocation until mutation.
   - *Implementation detail:* Wrap `withUnsafeFileSystemRepresentation` and gracefully fall back to `copyfile(3)` (`COPYFILE_CLONE | COPYFILE_RECURSIVE`) or standard copy when `errno == EXDEV` (cross-volume) or `ENOTSUP` (non-APFS external SSD).
2. **Deterministic `PORT_BASE` & `t3.json` Compatibility:**
   Each worktree row in `GRDB` claims a monotonic integer `slot` (`1..99`), assigning `PORT_BASE = 10000 + slot * 100` (e.g., `10100–10199`). A pure Swift `Codable` parser reads `<repo>/t3.json` setup/teardown hooks and templates `.env.local` port offsets without touching the primary checkout.
3. **Process Group Isolation & Anti-Zombie Reaper (`setpgid` + `libproc` + `kqueue`):**
   - **Spawning:** Use Apple's `swift-subprocess` (`Subprocess`) with `PlatformOptions.preSpawnProcessConfigurator` to set `POSIX_SPAWN_SETPGROUP` (or `POSIX_SPAWN_SETSID` when a new session is required) directly inside `posix_spawnattr_setflags`. This guarantees every agent run and dev server starts as its own process group leader (`pgid == child_pid`) without unsafe post-`fork()` Swift runtime calls.
   - **Tracking & Reaping:** Persist `(worktree_id, pgid, start_timestamp)` in `GRDB` immediately on spawn. On worktree teardown—or on app relaunch after a crash—call `libproc`'s `proc_listchildpids` (bridged via `@_silgenName("proc_listchildpids")` or Darwin's `libproc.h`) plus `kill(-pgid, SIGTERM)` followed by a 2-second grace timer and `kill(-pgid, SIGKILL)`.
   - **Exit Monitoring:** Attach `DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ...)` (backed by macOS `kqueue` `EVFILT_PROC`) for zero-polling exit detection.

#### B. Structured Agent Adapters & Attention Inbox (`AgentRuntime`)
A critical late-2026 insight: **avoid PTY screen-scraping for agent state.** Drive both primary agents via their official structured protocols inside dedicated Swift 6 actors:

| Agent | Invocation & Wire Protocol | Inline `[Allow]` / `[Deny]` Mechanism | Session Recovery |
|---|---|---|---|
| **Claude Code** | `claude --input-format stream-json --output-format stream-json --verbose --permission-prompt-tool stdio` | Permission requests arrive as structured JSON control messages on `stdout`; Swift actor emits `NeedsYou(ApprovalRequest)` to Attention Inbox and writes the JSON allow/deny decision to `stdin`. | `claude --resume <session-id>` (reads `~/.claude/projects/<slug>/<session-id>.jsonl`) |
| **OpenAI Codex CLI** | `codex app-server` (long-lived JSON-RPC 2.0 over `stdio`) | Server sends `item/commandExecution/requestApproval` or `item/fileChange/requestApproval` with request `id`; Swift actor responds with `accept`, `acceptForSession`, `decline`, or `cancel`. Also streams `turn/plan/updated` and `tool/requestUserInput`. | JSON-RPC `thread/resume` (backed by `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`) |
| **Fallback / Interactive CLI** | `openpty(3)` + `TIOCSWINSZ` ioctl (via `Foundation.Process` or `posix_spawn`) | Used only when the user explicitly toggles `⌘T` interactive terminal (`GhosttyKit`) or runs custom shell scripts. | N/A (ephemeral shell unless Phase 2 helper enabled) |

*Note on `swift-subprocess` vs. `openpty`:* In late 2026, `swift-subprocess` excels at pipe-based structured `stdin`/`stdout`/`stderr` streaming (`stream-json` and `codex app-server`) using `swift-system` `FileDescriptor`s under Swift 6 strict concurrency. For raw PTYs (if needed outside `GhosttyKit`), `Darwin.openpty` + explicit `TIOCSWINSZ` (avoiding the `0x0` window size trap that suppresses CLI progress output) remains necessary.

#### C. Storage & 60-Second Read-Only `statev2.sqlite` Importer (`StorageGRDB`)
- **`GRDB.swift` `DatabasePool` (WAL Mode):** Automatically enables SQLite WAL, allowing concurrent background reads (rendering multi-window diffs, searching transcripts, computing quota metrics) while serializing writes off the main actor. All record types are `struct ...: Codable, FetchableRecord, PersistableRecord, Sendable` (strictly avoiding legacy non-`Sendable` `GRDB.Record` classes).
- **Zero-Risk T3 Code Importer:** To guarantee zero corruption or lock contention with a running T3 Code instance, the importer copies `~/.t3/userdata/statev2.sqlite` (plus `-wal`/`-shm` if present, or opens with `Configuration.readonly = true` on a temp APFS `clonefile` snapshot) in `<50 ms`, extracts projects, thread metadata, and worktree paths via typed GRDB queries, imports `<repo>/t3.json`, and deletes the temp snapshot. Total migration time: **<5 seconds** (well inside the 60-second budget).

#### D. Bounded Splits, Multi-Window & `libghostty` (`TerminalGhostty` + `AppUI`)
- **AppKit Spine + SwiftUI Chrome:** Following the exact architectural lesson from Ghostty itself, **do not use pure SwiftUI `HSplitView` or `WindowGroup` for the core split tree or terminal hosts.** Pure SwiftUI triggers cascading view-body re-evaluations across multi-window states and fights AppKit's responder chain during split reparenting.
  - Use **`NSWindowController`** for `⌘N` multi-window isolation (each window owns an isolated store; closing a window deterministically deallocates its Metal/text resources).
  - Use **`NSSplitViewController`** for bounded recursive splits (`⌘D` vertical, `⌘⇧D` horizontal, `⌘⇧⏎` zoom/unzoom), enforcing `minThickness = 450` points directly via `NSSplitViewItem.minimumThickness` so panes never collapse into unusable slivers.
  - Use **`NSTextView` (TextKit 2, layer-backed)** / `CodeEditSourceEditor` for high-throughput diffs and markdown transcripts, and **SwiftUI (`NSHostingView`)** strictly for the Attention Inbox sidebar, approval cards, quota meter, and settings.
- **`GhosttyKit` (`libghostty`) Integration:**
  - Consume prebuilt `GhosttyKit.xcframework` + `GhosttyKitResources` via SPM (e.g., `libghostty-spm` or a pinned internal release built via `zig build -Demit-xcframework=true -Dxcframework-target=native -Demit-macos-app=false -Doptimize=ReleaseFast`). Never ship a non-`ReleaseFast` build—terminal throughput collapses under streaming output.
  - **Swift 6 Concurrency Trap:** `libghostty` exposes a C API (`ghostty.h`) with C function-pointer callbacks. Wrap the C surface inside an `@MainActor`-isolated `GhosttySurfaceView: NSView` backed by `CAMetalLayer`, and **never** duplicate `ghostty.h` in an Objective-C bridging header (use `GhosttyKit`'s native module map `import GhosttyKit` to avoid module redefinition errors).
  - Read `~/.config/ghostty/config` natively so power users inherit their exact font, theme, and keybinds on first launch.

#### E. Cache-Safe Quota Stretching (`QuotaRouter`)
All four validated quota features map cleanly to pure Swift actors with zero backend daemon:
1. **Per-Process Environment Locks:** Every spawned `Subprocess` constructs an explicit sanitized environment dictionary. Subscription runs (`claude` / `codex` OAuth) **strip** `ANTHROPIC_API_KEY` / `OPENAI_API_KEY`; Console API overflow runs **inject** the user's own Console API key and strip consumer OAuth session tokens. Zero OAuth proxying = 100% ToS-compliant.
2. **Cache-Safe 3-Law Guard & `<100K` Haiku Guard:** A pure Swift `QuotaPolicyEngine` tracks `(activeModel, contextTokens, lastTurnTimestamp, cacheTTL)` per session from `stream-json` usage events. It blocks mid-thread model downgrades when `idle < 5m` and `context > 30K` (preventing the $0.269 cold cache write penalty unless ≥8 turns remain), and enforces the `<100K` Haiku guard for cheap triage/summarization subtasks.
3. **1-Click `Plan → HANDOFF.md → Execute → ⌘⇧R Cross-Review`:** Orchestrated by `PhaseWorkflowActor`:
   - *Plan:* Opus generates a compressed `HANDOFF.md` (capped at ≤5K tokens = ~$0.0125 cold write).
   - *Execute:* Spawns a fresh Sonnet / Codex / Console-API session seeded solely with `HANDOFF.md` + worktree path.
   - *Cross-Review (`⌘⇧R`):* Runs `git diff` against the opposite provider (e.g., Codex reviewing Claude's patch, or Claude reviewing Codex's patch) in a clean read-only turn.
4. **80% Overflow & Claude Max $100 Console Credit Harvester:**
   - A non-destructive `statusLine` JSON shim + `DispatchSourceFileSystemObject` watcher on local Claude/Codex JSONL logs tracks the 5-hour/7-day quota bars in real time.
   - When the 5-hour bar crosses **80%**, new clean-context `Execute` and `Cross-Review` phases automatically route to the user's expiring **$100/mo Claude Max Console API credits** via direct Anthropic Messages API (`URLSession` async bytes) or API-key headless `claude -p`, displaying a per-turn savings receipt.

---

## 3. Process Survival Without a Heavy Daemon: 3-Way Architectural Shootout

This is the **make-or-break stress test** for Branch 2. If the macOS GUI app crashes (`SIGSEGV` in AppKit or `libghostty`), if the user hits `⌘Q`, or if **Sparkle 2** restarts the app to install an update, what happens to active Claude/Codex sessions and `⌘T` shells?

### Option (a): Tiny Swift Helper Executable (`agent-helper`) via XPC vs. `SMAppService` LaunchAgent

First, a critical macOS systems distinction that trips up many Swift developers:
- **Embedded XPC Services (`NSXPCConnection`) DO NOT survive a main app crash or Sparkle 2 update.** An XPC service inside `Contents/XPCServices/` is lifecycle-bound to its host application bundle. If the main app crashes (`SIGSEGV`) or quits for Sparkle, `launchd` invalidates the connection and reaps the XPC process. **XPC is disqualified for crash survival.**
- **A `launchd` LaunchAgent (`SMAppService.agent`) DOES survive.** Registered via `SMAppService.agent(plistName:)`, a lightweight Swift executable (`agent-helper`) runs independently in the user's login session, owns child `Subprocess` pipes and PTYs, and communicates with the GUI over a Unix Domain Socket (with optional `launch_activate_socket` + `SCM_RIGHTS` FD passing or buffered byte/JSON streaming).

**Why Option (a) is a trap on Day 1:**
1. **macOS Sequoia/Tahoe Permission Friction:** Registering *any* LaunchAgent via `SMAppService` in a Developer ID–signed app triggers a mandatory, non-suppressible macOS system notification (*"[App] added something that can run in the background"*) and requires user approval in *System Settings → Login Items & Extensions*.
2. **The Sparkle 2 Version-Mismatch Trap:** Sparkle 2 quits the GUI, swaps `/Applications/App.app` on disk, and relaunches the new GUI—while the **old** `agent-helper` binary remains executing in RAM holding active PTYs/pipes. If the update changed the UDS wire schema, the new GUI crashes or fails to attach unless you build versioned backward-compatible wire protocols *and* an idle-drain self-restart loop into `agent-helper`.
3. **You Just Re-Invented `agentd` in Swift:** Once `agent-helper` holds PTYs, buffers unread `stream-json` events while the GUI is disconnected, handles UDS reconnection, and manages versioned handshakes across Sparkle updates, you have written **~1,800–2,500 LOC of daemon infrastructure**. You kept one language (Swift), but you gave back ~1.5–2 weeks of Branch 2's velocity advantage.

### Option (b): `tmux` / `abduco` / `dtach`-Backed Survival

Wrapping each session in `dtach`, `abduco`, or `tmux` delegates crash survival to a battle-tested C binary over Unix Domain Sockets.

**Why Option (b) fails for this product:**
1. **Wrong Abstraction for Structured Agent Pipes:** `claude --output-format stream-json` and `codex app-server` are **JSON-RPC/NDJSON pipes**, not interactive terminal UIs. Running them inside `tmux` or `dtach` corrupts JSON framing with terminal escape codes, line wrapping, and PTY echo modes.
2. **`dtach`/`abduco` Reattach Rendering Glitches:** Because `dtach`/`abduco` do not maintain a virtual terminal screen buffer, reattaching after a GUI crash or into a differently sized `NSSplitView` pane frequently produces corrupted TUI layouts and missed `SIGWINCH` redraws.
3. **`tmux` Breaks `libghostty` Ergonomics:** Running `tmux` inside `GhosttyKit` (`⌘T`) hijacks native scrollback, breaks mouse selection/OSC sequences, requires shipping/managing a `tmux` binary or conflicting with the user's `~/.tmux.conf`, and degrades the exact "native Ghostty feel" that differentiates the app from T3 Code.

**Verdict on Option (b):** **Reject** for core agent sessions. At most, allow power users to opt into `tmux` inside their own `~/.zshrc` for `⌘T` shells.

### Option (c): Graceful Sparkle Drain + `claude --resume` / `codex resume` Reattach (Pure Monolith)

Instead of keeping processes alive *across* a GUI death, Option (c) eliminates **planned** interruptions completely and makes **unplanned** crash recovery near-instant using the CLIs' native disk-backed JSONL transcripts.

**How it works across all 3 interruption scenarios:**
1. **Sparkle 2 Auto-Updates (Zero Lost Work):**
   Implement `SPUUpdaterDelegate.updater(_:shouldPostponeRelaunchForUpdate:untilInvoking:)`. When Sparkle downloads an update while 1+ agents are in `Working` state:
   - The app postpones the relaunch automatically and shows a subtle top-bar pill: *"Update v1.2 ready — will restart when 2 turns finish [Drain & Restart Now]"*.
   - New turns queue; active turns finish cleanly to disk (writing their final JSONL lines and `GRDB` state).
   - Once `activeWorkingCount == 0`, the app persists all open window/split layouts + `(worktree_id, agent_type, cli_session_id)` to `GRDB`, cleanly shuts down child processes, invokes Sparkle's `installHandler()`, swaps the bundle, and relaunches.
   - On relaunch (`<300 ms`), the app restores the exact `NSSplitView` layout and transparently re-opens each agent via `claude --resume <session-id>` or `codex app-server` `thread/resume`. **Zero lost tokens, zero version-skew bugs.**
2. **Intentional `⌘Q` Quit:**
   If any agent is `Working` or any `⌘T` dev server is active, `applicationShouldTerminate` prompts: *"2 agents are mid-turn. [Finish Turns & Quit] [Force Quit]"*—mirroring native macOS document-app safety.
3. **Unexpected GUI Crash (`SIGSEGV` / `EXC_BAD_ACCESS`):**
   - Because Claude Code and Codex CLI flush every completed step and tool result to `~/.claude/projects/.../*.jsonl` and `~/.codex/sessions/.../rollout-*.jsonl`, and `GRDB` WAL commits every turn/PGID state durably, **no prior conversation context or written code is lost.**
   - On relaunch, `CrashRecoveryCoordinator` reads `active_pgids` from `GRDB`, verifies via `libproc` whether any orphaned child dev servers survived, reaps them cleanly, and surfaces a 1-click **"Resume 2 Interrupted Sessions"** banner that runs `claude --resume` / `thread/resume`.
   - **What IS lost on an unexpected crash:** Only the single in-flight streaming LLM generation or an active mid-turn shell command (e.g., a 5-minute `pytest` run that hadn't finished).

### Survival Comparison Matrix

| Criterion | (a) Swift `SMAppService` LaunchAgent (`agent-helper`) | (b) `tmux` / `abduco` / `dtach` | (c) Graceful Drain + `--resume` (Pure Monolith) |
|---|---|---|---|
| **Survives GUI `SIGSEGV` Mid-Turn?** | **Yes** (full pipe + PTY continuity) | **Partial** (PTY yes; breaks `stream-json`/JSON-RPC) | **No** (loses in-flight turn only; recovers full history via `--resume`) |
| **Survives Sparkle 2 Update?** | **Complex** (old binary stays in RAM; needs versioned UDS protocol) | **Yes** (for PTYs only) | **Yes — Cleanly** (Sparkle `shouldPostponeRelaunch` drains turns first) |
| **macOS Background Items Prompt?** | **Yes** (mandatory Sequoia/Tahoe alert) | **No** | **No** (zero background daemon friction) |
| **Native `libghostty` Fidelity** | **High** (if PTY bytes proxied cleanly) | **Poor** (`tmux` fights scrollback/OSC; `dtach` glitches resize) | **100%** (direct `GhosttyKit` surface) |
| **Engineering Cost (Solo Dev)** | **+1.5–2.0 weeks** | **+1.0 week** (and ongoing PTY bugs) | **+2 days** (Sparkle delegate + `GRDB` recovery) |
| **Day-1 Recommendation** | **Defer to v1.1** (if crash rate >0.5% or users demand persistent `⌘T`) | **Reject** | **Winner for Branch 2 v1.0** |

---

## 4. Solo-Dev Velocity, Timeline vs. Branch 1, & Strategic Ceiling

### 4.1 Week-by-Week Build Plan (Branch 2 All-Swift Monolith)

Assuming a solo senior macOS/Swift engineer working full-time (40–50 hrs/wk) with AI coding assistance:

| Week | Milestone & Concrete Deliverables | Key Risk Retired |
|---|---|---|
| **Week 1** | **AppKit Spine + `GhosttyKit` Spike:** Xcode/SwiftPM workspace (Swift 6 strict concurrency), `NSWindowController` (`⌘N`), `NSSplitViewController` bounded splits (`⌘D`/`⌘⇧D`/`⌘⇧⏎`, ≥450pt min width), `GhosttyKit.xcframework` `⌘T` terminal toggle with Metal reparenting. | **Kill Gate #1:** Proves `GhosttyKit` Metal views reparent across splits/windows without keyboard/IME focus bugs or crashes. |
| **Week 2** | **Storage + Zero-Config Worktree Sandbox:** `GRDB.swift` `DatabasePool` (WAL) schema + `ValueObservation`, `Darwin.clonefile(2)` APFS worktree creator, `PORT_BASE` allocator, `t3.json` parser, `setpgid` + `libproc` zombie reaper, 60s read-only `statev2.sqlite` importer. | **Kill Gate #2:** Real T3 Code `statev2.sqlite` imports in <5s read-only; worktree clone <200ms; zero zombie dev servers on teardown. |
| **Week 3** | **Structured Agent Runtime (`Claude` + `Codex`):** `ClaudeStreamAdapter` (`stream-json` + `--permission-prompt-tool stdio`) and `CodexAppServerAdapter` (`codex app-server` JSON-RPC 2.0) as Swift 6 actors with `swift-subprocess`. | **Kill Gate #3:** Real multi-turn coding + live permission interception works without PTY scraping. |
| **Week 4** | **Attention Inbox & Native Diff/Transcript UI:** Reactive `Needs You / Ready to Review / Working / Done` sidebar, 1-keystroke inline `[Allow]`/`[Deny]`, `⌘⇧U` global urgent jump, `NSTextView` (TextKit 2) / `CodeEditSourceEditor` diff viewer. | Validates the core "T3 Code killer" UX loop end-to-end on daily dogfooding. |
| **Week 5** | **Cache-Safe Quota Router & Credit Harvester:** Per-process env locks, `<100K` Haiku guard, 3-Law cache-warmth tracker, `statusLine` + JSONL file watchers, 1-click `Plan → HANDOFF.md → Execute → ⌘⇧R Cross-Review`, 80% overflow to Claude Max $100 Console API credits. | Validates honest per-turn savings receipts and 100% ToS-compliant credential isolation. |
| **Week 6** | **Minimal Process Survival + Sparkle 2 + Hardening:** Sparkle 2 `shouldPostponeRelaunch` graceful turn drain, `GRDB` PGID crash reaper + 1-click `--resume` / `thread/resume` recovery, Developer ID signing + notarization + `brew install --cask`. | **Public Beta Ship Gate:** <300ms cold start, <200MB RAM (4 active panes), 48h zero-crash dogfood soak. |
| **Week 7–8** | **v1.0 Polish & Escape-Hatch Evaluation:** Edge-case polish (multi-display ProMotion 120Hz, IME/dead keys, large 10K-line diffs, crash telemetry). Decide based on real beta telemetry whether v1.1 needs the Swift `agent-helper` LaunchAgent. | **Polished v1.0 Release.** |

### 4.2 Exact Time Saved vs. Branch 1 (Swift UI + Rust `agentd`)

| Workstream | Branch 1 (Swift UI + Rust `agentd`) | Branch 2 (All-Swift 6 Monolith) | Delta |
|---|---|---|---|
| Repo, CI, dual-toolchain (`cargo` + `xcodebuild`), universal binary bundling | 0.5–1.0 wk | 0.2 wk | **-0.5 wk** |
| UDS IPC protocol, JSON-RPC framing, reconnect replay buffer, auth, type sync | 1.5–2.0 wks | 0.0 wk (direct Swift actors) | **-1.75 wks** |
| Sandbox (`clonefile`, `setpgid`/`kqueue`, `statev2.sqlite` importer) | 1.5 wks | 1.0 wk (`Darwin` + `GRDB`) | **-0.5 wk** |
| Agent adapters (`claude stream-json`, `codex app-server`) + Quota Router | 2.0 wks | 2.0 wks | **0.0 wk** |
| Native macOS UI (`AppKit` splits + `GhosttyKit` + diffs + Attention Inbox) | 2.5 wks | 2.5 wks | **0.0 wk** |
| Sparkle 2 + survival + packaging/notarization | 1.0 wk (daemon version-skew + Sparkle) | 0.5 wk (graceful drain + `--resume`) | **-0.5 wk** |
| **Total to Public Beta / v1.0** | **8–10 weeks** | **6 weeks (Beta) / 7–8 weeks (v1.0)** | **Saves ~2.5–3.25 weeks (~30%)** |

### 4.3 The macOS-Only Ceiling (What You Permanently Trade Away)

Cutting Rust `agentd` is **not free**—it locks in three structural ceilings:
1. **Zero Cross-Platform Reuse:** If Windows or Linux demand materializes (e.g., team adoption where 30% of engineers are on Linux), `WorktreeSandbox`, `AgentRuntime`, and `QuotaRouter` cannot be lifted onto Linux without rewriting Darwin-specific APIs (`clonefile`, `libproc`, `kqueue`) and maintaining Swift-on-Linux builds. Branch 1's Rust `agentd` compiles for Linux/macOS on Day 1.
2. **No Headless Remote / SSH Daemon Story:** You cannot deploy `agentd` onto a beefy remote Linux devbox and connect your Mac GUI over SSH forwarding. Branch 2 is strictly a **local-Mac-machine** orchestrator.
3. **Single-Process Blast Radius:** Because `GhosttyKit` (Zig/C + Metal) and `AppKit` share an address space with `AgentRuntime`, *any* C-interop memory bug or unhandled Swift fatal error in the UI immediately terminates all running child processes until relaunch + `--resume`.

### 4.4 Hard Kill Criteria (When to Abort Branch 2 and Pivot to Branch 1)

Enforce these binary gates before investing past Week 4:
1. **Week 1 Gate (`GhosttyKit` Stability):** If `GhosttyKit` Metal view reparenting across `NSSplitViewController` / `⌘N` windows triggers >1 crash per day during stress resizing or Swift 6 C-callback isolation causes deadlocks → **Cannot rely on single-process monolith** (must isolate `AgentRuntime` out-of-process immediately).
2. **Week 3 Gate (Structured Protocol Fidelity):** If either Claude Code's `--permission-prompt-tool stdio` or `codex app-server` breaks or drops interactive approvals on real repos, forcing a fallback to raw PTY screen-scraping → **Pivot to Branch 1** (Rust `portable-pty` + OSC state machine is far stronger for raw PTY multiplexing).
3. **Week 6 Gate (Crash & Memory Budget):** If cold launch exceeds **400 ms**, 4-pane RAM exceeds **250 MB**, or unexpected GUI crash rate exceeds **0.5% of active coding sessions** → **Extract `agent-helper` LaunchAgent** (or migrate backend to Rust `agentd`) before v1.0.
4. **Market Gate (90 Days Post-Beta):** If >25% of inbound GitHub/Discord requests demand **Linux/remote-SSH headless workers** → Freeze monolith backend expansion and port `AgentRuntime` + `QuotaRouter` to Rust `agentd`.

---

## 5. Structured Verdict & Self-Score

### Make-or-Break Check Results
- **Can Swift 6 + Darwin + `GRDB` + `GhosttyKit` replace Rust `agentd` completely on Day 1?** **PASS.** Every required OS primitive (`clonefile`, `setpgid`, `libproc`, `kqueue`, SQLite WAL, `swift-subprocess`, `GhosttyKit`) is first-class on macOS with zero IPC/codegen tax.
- **Can running Claude/Codex sessions survive crashes/updates without a heavy daemon?** **CONDITIONAL PASS.** Sparkle 2 updates achieve **zero lost work** via `shouldPostponeRelaunch` graceful turn drain + `--resume`/`thread/resume`. Unexpected GUI crashes recover full session history via disk JSONL transcripts, losing *only* the single in-flight turn (acceptable for v1.0; unacceptable if GUI crash rate >0.5% or users run unattended 20-minute `⌘T` jobs).
- **Does cutting Rust materially accelerate a solo dev?** **PASS.** Saves **2.5–3.25 weeks** (~30% faster to Public Beta), slashing the highest-slip-risk systems work (UDS protocol, reconnect buffers, dual-toolchain CI, Sparkle daemon version skew).

### Real Timeline
- **Public Beta:** **6 weeks** (vs. 8–9 weeks for Branch 1 Rust `agentd`).
- **Polished v1.0:** **7–8 weeks** (vs. 10 weeks for Branch 1).
- **Optional v1.1 (`agent-helper` Swift LaunchAgent if needed):** **+1.5–2 weeks** post-launch.

### Top 3 Strengths
1. **Fastest Path to Native Physics (~150 MB RAM, <300 ms Launch):** Ships the exact "Ghostty vs. Electron" visceral contrast 3 weeks sooner by eliminating polyglot IPC, codegen, and daemon lifecycle overhead.
2. **Zero Background-Daemon Friction on Modern macOS:** Avoids macOS Sequoia/Tahoe's mandatory `SMAppService` *"Background Items Added"* permission nags and Sparkle 2 binary-swap protocol version mismatches on Day 1.
3. **End-to-End Type Safety & Reactive Simplicity:** Swift 6 actors + `GRDB.swift` `DatabasePool` `ValueObservation` wire structured `stream-json`/`codex app-server` events directly to the Attention Inbox and multi-window UI in one compiler and one debugger.

### Top 3 Failure Modes
1. **Single-Process Blast Radius (`GhosttyKit` / AppKit Crash):** A single Metal/C-callback crash in `libghostty` kills all active child processes and `⌘T` dev servers simultaneously, forcing `--resume` recovery and losing any mid-flight tool execution.
2. **Hard macOS-Only & Local-Only Ceiling:** Zero path to Linux/Windows or remote SSH devbox workers without rewriting the entire backend in Rust/Go later.
3. **Silent Creep Back Into a Daemon:** If beta users demand persistent `⌘T` dev servers across `⌘Q` or crash-proof 15-minute test runs, adding a Swift `SMAppService` `agent-helper` ends up rebuilding 70% of `agentd` in Swift—with worse cross-platform leverage than starting in Rust.

### Self-Score: **89 / 100**
*(Unbeatable solo-dev velocity and macOS-native cleanliness for a 6-week Public Beta; docked 11 points strictly for single-process crash blast radius [-6] and zero Linux/remote-SSH daemon portability [-5].)*
