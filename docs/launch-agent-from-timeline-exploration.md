# Launch agent from timeline — feature exploration

**Date:** 2026-07-17  
**Status:** Tier A + B implemented in the app (2026-07-17). Tier C/D still future.  
**Context:** The metro map is strong for *inspecting* long Codex runs (stations, tool I/O, subagents, failures, time scale). It used to be mostly static: click a circle → inspector. This note explores (and now partially implements) **opening Codex from a station**, including **starting from a point mid-run**.

**Related docs:**

- [`docs/feature-roadmap-exploration.md`](./feature-roadmap-exploration.md) — product shortlist (depth, judgment, memory, presence)
- [`docs/codex-run-graph-schema.md`](./codex-run-graph-schema.md) — graph contract, event model, non-goals
- [`macos/AgentRunMap/README.md`](../macos/AgentRunMap/README.md) — app behavior, Better titles via Codex CLI

---

## Short answer

**Yes — partially today, and much more with a bit of work.**  
The map already has almost all of the *identity* needed to act; what’s missing is **actions on click** and, for true “start from the middle of a long run,” a deeper Codex API than the simple CLI.

Today the app is an excellent **postmortem / inspector**. It is not yet a **launcher / time machine**.

---

## Problem statement

Desired UX:

1. Click any circle on the map (user turn, verify failure, mid-run station, etc.).
2. Beyond inspect tools / outputs, be able to:
   - **Resume** the session you’re looking at, or
   - **Start / fork an agent from that point**, or
   - **Hand that moment’s context** to Codex / Claude / Grok / another tool easily.

Long-run example: thrash at turn 18 → select failed verify → **fork from previous good turn** → prompt: “Don’t retry SSH that way; use the bastion path.”

---

## What the app can do right now

Clicking a station already:

| Action | Status |
|--------|--------|
| Select station → inspector (message, tools, I/O crumbs) | Yes |
| Drill into tool groups / children | Yes |
| Open child **subagent** rollout from purple branch | Yes |
| **Copy .md** handoff of the whole map (⌘⇧C) | Yes — good bridge into *any* agent |
| Run Codex for Better titles | Yes (`codex exec`) |
| Resume / fork Codex at that station | **Yes** (inspector + context menus + header) |
| Launch Terminal with `codex resume …` | **Yes** (Apple Terminal) |
| Fork from here (mid-run) | **Yes** (app-server + soft fallback) |
| Copy station handoff | **Yes** |

So the graph is rich and mostly static; the “do something with this moment” layer is thin.

### Data the graph already exposes (useful for launch)

From session / graph payload (see Swift models + `scripts/codex_run_graph.py`):

- `session_id` (UUID)
- `rollout_path`
- `cwd`
- `parent_session_id` / `child_session_id` (subagent tree)
- Station `kind`, titles, timestamps, tool I/O crumbs, files, sample commands
- Markdown export for full-map handoff

### Data not yet on UI nodes (needed for mid-run fork)

- Codex **`turn_id`** UUIDs (present in rollouts on `task_started` / `turn_context`)
- Stable mapping station → turn (schema design mentions `event_ids`; live UI payload is thinner)

---

## What Codex supports (CLI 0.143.0, local probe)

Probed on 2026-07-17 with `codex` from Homebrew (`codex-cli 0.143.0`).

### 1. Whole-session resume / fork — easy, real today

```bash
codex resume <session_uuid> [optional prompt]
codex fork   <session_uuid> [optional prompt]
codex exec resume <session_uuid> "continue from here…"
```

Also useful:

```bash
codex -C <cwd> …          # working root
codex app <path>          # Codex desktop (if installed)
```

Agent Run Map already has `session_id` + `cwd` + `rollout_path` on every graph. The app could:

1. Right-click a session or any station  
2. **Open Terminal** (or iTerm) in that `cwd`  
3. Run `codex resume <id>` or `codex fork <id>`

That’s a solid first product wedge: **map → living agent** with almost no new parsing.

### 2. “Start from the middle of the run” — possible, not via plain CLI

Codex’s experimental **app-server** protocol (JSON-RPC over stdio / unix / ws) exposes methods relevant to this feature. Schema can be regenerated with:

```bash
codex app-server generate-json-schema --out /tmp/codex-schema
```

| Method | Meaning |
|--------|---------|
| `thread/resume` | Load/rejoin a thread by `threadId` or path |
| `thread/fork` | Fork into a **new** thread |
| `thread/fork` + **`lastTurnId`** | Fork **through that turn inclusive**; later turns are dropped |
| `thread/rollback` | Drop last *N* turns — **deprecated**, history only (does **not** undo files) |

So the exact feature (“click turn 12 of 30 and continue from there”) maps cleanly to:

```text
thread/fork { threadId, lastTurnId }
```

`ThreadForkParams` (from generated schema) includes:

- **Required:** `threadId`
- **Key optional:** `lastTurnId` — *“Optional last turn id to fork through, inclusive. When specified, turns after `last_turn_id` are omitted from the fork. The referenced turn cannot be in progress.”*
- Other overrides: `cwd`, `model`, `sandbox`, `approvalPolicy`, `config`, `ephemeral`, `threadSource`, etc.

**Turn IDs exist in rollouts.** Example sources:

- `event_msg` / `task_started` → `payload.turn_id`
- `turn_context` → `payload.turn_id`

Agent Run Map currently **does not surface** these on graph nodes. That’s a mapping gap, not a missing capability in Codex.

#### Important limits

- **Conversation ≠ disk.** Forking history does not restore the repo to that moment. Files may already include later edits. True time-travel needs git worktrees / checkpoints / a file filmstrip.
- App-server is labeled **experimental**; the public CLI does **not** expose `lastTurnId` (only full-session resume/fork).
- Compaction seams can make “context at turn N” different from “raw log up to turn N.”
- Prefer **fork** over **resume** for “what if” exploration; use resume for “keep going on this thread.”

### 3. Subagent context (related, not the same)

Codex subagents use `fork_turns` (`none` / `all` / positive integer) for *how much parent context a spawn gets*. That is spawn-time context for multi-agent, not UI “branch from station 7 on the parent map.”

### 4. Handoff pattern already in the product

**Copy .md** is the right universal pattern: bounded narrative → paste into Codex / Claude / Grok / anything.

Missing piece for station-level agency:

- **Station-scoped** handoffs (“everything up to *this* turn + this node’s evidence”)
- Optional prompt template: “Continue from this point; focus on …”

CLI already supports full-run Markdown:

```bash
python3 scripts/codex_run_graph.py /path/to/rollout.jsonl \
  --markdown --full --all -o run-handoff.md
```

---

## Other agents

| Tool | Resume whole session | Fork / branch | Mid-history start |
|------|----------------------|---------------|-------------------|
| **Codex CLI** | `resume` / `fork` | Yes (whole session) | Via app-server `lastTurnId`, not CLI |
| **Claude Code** | `--resume` / `--continue` | `--fork-session`, `/branch` | `/rewind` + checkpoints (stronger “go back” story) |
| **Grok agent** | `--continue` / resume | `--fork-session` | Session-level; no station-level API found in this pass |
| **Any agent** | — | — | Markdown / prompt handoff from the map |

Cross-agent deep resume can wait until Codex depth is excellent (consistent with existing roadmap). **Markdown handoff** already works everywhere.

Claude Code notes (for later multi-provider work):

- Sessions under `~/.claude/projects/…`
- `claude --resume [id]`, `--fork-session`, in-session `/branch`, `/rewind`, `/export`
- Fork is conversational; filesystem isolation still needs git worktrees

Grok Build TUI notes:

- A hypothetical `~/.local/bin/example-agent` may support `--continue`, resume-style flags, `--fork-session`, and `--cwd`

---

## Feasibility ladder (recommended order)

### Tier A — Ship-shaped, low risk (days)

Context menu / inspector buttons:

1. **Resume in Terminal** → `codex resume <session_id>` at `cwd`
2. **Fork in Terminal** → `codex fork <session_id>`
3. **Copy resume / fork command**
4. **Copy station handoff** → markdown for *this node / prefix of spine* (extends existing Copy .md)
5. **Reveal rollout in Finder** (optional)

This turns the map from “look” into “act” without touching app-server.

**Implementation sketch (macOS):**

- Resolve `codex` path the same way the Better titles action does (`CODEX_CLI` / defaults / PATH).
- Open Terminal via AppleScript / `NSWorkspace` with a command string, or write a short `.command` script.
- Always `cd` to graph `session.cwd` when present.
- Prefer **fork** when the user is exploring an alternate path; **resume** when continuing the same thread.

### Tier B — Mid-run fork (real “click in the middle”)

1. **Parser:** attach Codex `turn_id` (and optional event seq / first-last event refs) to spine stations in `codex_run_graph.py` JSON.
2. **Client:** talk to `codex app-server` (stdio or unix socket / proxy) with `thread/fork` + `lastTurnId`.
3. **UI:** **“Fork from here”** on a turn circle; optional prompt field.
4. **Fail soft:** if app-server/protocol fails, degrade to Tier A full-session fork + station markdown prompt.
5. **Version pin:** regenerate schema against installed Codex; document supported CLI range.

This is the feature that matches the mental model most closely.

### Tier C — Honest time machine (harder, highest value for long coding runs)

- History fork (Tier B)
- **+** git worktree / stash / commit pin near that timestamp when available
- **+** “what changed on disk” filmstrip (roadmap item) so users see world state
- Optional later: Claude-style rewind only if Claude sessions are mapped

Without disk restore, “start from middle” is a **conversational branch**, not full world restore. Users will feel that gap on long coding runs.

### Tier D — Live cockpit (orthogonal but compounds)

- Live tail of the open rollout (roadmap “session in progress”)
- “Jump to running Codex” if app-server can rejoin a live `threadId`
- Badge live sessions in the sidebar

---

## Interaction sketch

```text
Click station
  ├─ Inspect (current)
  ├─ Open subagent map (if any)
  ├─ Copy handoff (node / up-to-here / full)
  ├─ Resume session…       → Terminal: codex resume <id>
  ├─ Fork session…         → Terminal: codex fork <id>
  ├─ Fork from here…       → app-server thread/fork + lastTurnId
  └─ Ask agent about this… → codex exec / new session + station markdown
```

Suggested defaults:

| User intent | Action |
|-------------|--------|
| Continue where I left off | Resume whole session |
| Try a different approach without losing history | Fork whole session |
| Branch after a specific good/bad turn | Fork from here (`lastTurnId`) |
| Use Claude / Grok / another tool | Copy station or prefix handoff |
| Debug what happened | Stay in inspector (tool I/O, failures) |

---

## Fit with existing product arc

Existing arc in the feature roadmap:

1. **Depth** — tool I/O + subagent jump  
2. **Judgment** — failure/recovery + time density  
3. **Memory** — session compare + narrative export  
4. **Presence** — live tail  

**Agency** (launch / resume / fork from the map) sits naturally between Depth and Presence:

| Arc | Role of “launch from map” |
|-----|---------------------------|
| Depth (inspect) | Evidence you need before you restart |
| **Agency (this doc)** | Resume / fork / handoff from a station |
| Judgment | Failure highlight → “fork from last good turn” |
| Presence | Live session + rejoin |

It does not replace tool I/O; it **uses** it. Inspect the bad verify, then launch from the previous turn.

---

## Risks and non-goals

### Risks

- **Don’t silently mutate sessions** — prefer fork for “what if,” resume for “keep going.”
- **Sandbox off** already lets the app shell out; launching interactive Codex is a bigger UX/security surface (Terminal control, approvals).
- **App-server churn** — bind to generated schema, pin Codex version, degrade to CLI resume/fork.
- **Don’t claim disk time-travel** unless files are also restored.
- **Secrets in handoffs** — rollouts and Markdown may contain paths, commands, and output; same privacy bar as existing Copy .md / Better titles.
- **Subagent vs parent** — “resume” on a purple subagent station should target `child_session_id`, not always the parent.

### Non-goals (for a first cut)

- Full IDE embed of Codex TUI inside Agent Run Map  
- Multi-provider deep resume (Claude/Grok session maps) before Codex path is excellent  
- Automatic file rollback without explicit git/worktree UX  
- Mid-tool-call resume (fork at completed turns only; app-server forbids in-progress turn as `lastTurnId`)

---

## Open questions (for a later design pass)

1. **Terminal host:** Apple Terminal only, or also iTerm / Warp / Ghostty via user preference?
2. **Default verb on double-click:** inspect only, or “inspect + secondary actions in inspector”?
3. **Turn ID attachment:** attach to all spine nodes, or only `turn` / `goal` / `outcome`?
4. **App-server lifecycle:** spawn per action, or long-lived daemon (`codex app-server daemon` / remote-control)?
5. **After fork:** auto-refresh session list and open the new fork’s map when the new rollout appears?
6. **Prefix handoff compression:** how aggressive for a 40-turn session when forking at turn 12?
7. **Git integration scope:** optional “create worktree at nearest commit before this turn” as Tier C?

---

## Suggested next steps (when leaving exploration)

1. Write a short UX mock / inspector footer for Tier A actions only.  
2. Spike: from Swift, open Terminal with `codex resume <known-session-id>` in a real `cwd`.  
3. Spike: emit `turn_id` on one spine node from `codex_run_graph.py`.  
4. Spike: one `thread/fork` call with `lastTurnId` against app-server; document protocol quirks.  
5. Only then: PR plan for Tier A → Tier B.

---

## Appendix A — Codex CLI commands (reference)

```bash
# Interactive
codex resume [SESSION_ID] [PROMPT]
codex resume --last
codex fork [SESSION_ID] [PROMPT]
codex fork --last

# Non-interactive
codex exec resume [SESSION_ID] [PROMPT]
codex exec resume --last "…"

# Desktop
codex app [PATH]

# Experimental protocol surface
codex app-server --listen stdio://
codex app-server generate-json-schema --out ./schema
codex mcp-server   # different surface (MCP tools), not required for map launch
```

Better titles in the app already use a constrained `codex exec` path; resume/fork would be a **different**, interactive-oriented integration.

---

## Appendix B — App-server methods of interest

From generated protocol schema (Codex 0.143.0-era probe):

| Client method | Role for this feature |
|---------------|------------------------|
| `thread/resume` | Reopen full session by id/path; rejoin if already running |
| `thread/fork` | New thread from history; optional **`lastTurnId`** for mid-run branch |
| `thread/rollback` | Deprecated; drop last N turns (history only, not files) |
| `turn/start` / `turn/steer` | Drive a resumed/forked thread programmatically (deeper embed) |

Fork response threads include `forkedFromId` when applicable — useful later for map edges between original and forked sessions (sidebar already shows Codex-style fork numbering `(2)`, `(3)` for similarly titled sessions).

---

## Appendix C — Rollout identity (source of truth)

```text
~/.codex/sessions/YYYY/MM/DD/rollout-<local-timestamp>-<session-uuid>.jsonl
```

- Session UUID appears in filename and `session_meta` payload.
- Child/subagent rollouts often set `thread_source: "subagent"` and `forked_from_id` / `parent_thread_id`.
- User forks of a parent session also carry parent links — the map’s fork numbering is list-side heuristics on titles/mtime; true lineage is in rollout metadata.

---

## Bottom line

| Question | Answer |
|----------|--------|
| Can the app open Codex in context of a session? | **Yes — easily** via `codex resume` / `fork` + `cwd` + `session_id` already in the graph. |
| Can you click the *middle* of a long run and continue from there? | **Yes in principle** via app-server `thread/fork` + `lastTurnId`; needs turn IDs on graph nodes + a small protocol client. Not a one-liner CLI today. |
| Can you use that info with other agents? | **Yes** — station/session Markdown handoff (full-map export already exists). |
| Is the map only static forever? | No — inspection is done; **agency** is the next product layer. |

**Pragmatic build order:**

1. **Tier A** — Terminal resume/fork + station copy  
2. **Turn IDs in the graph** — unlock mid-run fork  
3. **App-server fork-from-here** — the “click the middle of the long run” moment  
4. **Tier C** only if users need world-state restore, not just conversation branch  
