# Codex Run Graph — Schema & Worked Examples

**Status:** draft contract with a working prototype implementation
**Scope:** Codex only (Claude deferred)  
**Goal:** Define the contract between parsers, graph builders, and UI before any app code.

> The current Python/Swift prototype uses a reduced UI payload (`spine` plus
> direct node fields). The richer `RunGraph` interface below remains the target
> contract; fields such as explicit edges, warnings, metrics, and event IDs are
> not all emitted yet.

This document describes how we turn a Codex `rollout-*.jsonl` into a scannable **run map** (spine + branches), not a raw log viewer.

---

## 1. Design principles

1. **Deterministic first.** v1 uses no LLM. Same file → same graph.
2. **Compress aggressively.** Target **≤ 40 visible nodes** for a multi-hour session (not hundreds of tool calls).
3. **Prefer author intent when present.** `update_plan` is the best free spine; otherwise use user turns.
4. **True branches only when explicit.** Subagents (`spawn_agent` / `sub_agent_activity` / child rollouts) are real tree edges. Heuristic “strategy changes” are optional badges, not topology.
5. **Store refs, not blobs.** Graph nodes point at source events; full tool output stays on disk until detail view.
6. **Fail soft.** Unknown tool names, missing outputs, and compaction gaps become warnings — never crash the parse.

---

## 2. Source of truth (Codex on disk)

### 2.1 Location

```text
~/.codex/sessions/YYYY/MM/DD/rollout-<local-timestamp>-<session-uuid>.jsonl
~/.codex/archived_sessions/...   # optional later
```

Optional discovery aids (not required for v1 parse):

- `~/.codex/state_*.sqlite` `threads` table (id, rollout_path, cwd, title, …) when present
- `~/.codex/session_index.jsonl` / history files if useful for listing

### 2.2 Top-level JSONL record

Every line is roughly:

```json
{
  "timestamp": "2026-02-09T13:59:04.551Z",
  "type": "session_meta | response_item | event_msg | turn_context | compacted | …",
  "payload": { }
}
```

| `type` | Parse? | Role |
|--------|--------|------|
| `session_meta` | yes | Session identity, cwd, git, subagent parent links |
| `event_msg` | yes | User/agent-visible stream + tasks + subagent activity |
| `response_item` | yes | Tool calls, outputs, model messages, reasoning items |
| `turn_context` | metadata only | Model/cwd/sandbox per turn — do not graph as nodes |
| `compacted` | yes (marker) | Context replacement seam |
| `world_state` | skip v1 | Large environment dump |
| `inter_agent_communication_metadata` | skip / light | Signal only |
| unknown | warn + skip | Forward compatible |

### 2.3 Tool name drift (normalize)

Codex versions use different names for the same idea. Adapters **must** normalize:

| Canonical tool family | Observed names |
|----------------------|----------------|
| `command` | `shell_command`, `exec_command`, `exec` |
| `patch` | `apply_patch` |
| `plan` | `update_plan` |
| `spawn_agent` | `spawn_agent` |
| `user_input` | `request_user_input` |
| `web_search` | `web_search_call` / related |
| other | keep raw name under `tool_raw` |

---

## 3. Layered model

```text
JSONL file
   │
   ▼
┌──────────────────┐
│  SessionRef      │  Layer 0 — inventory / menu bar list
└────────┬─────────┘
         │ parse
         ▼
┌──────────────────┐
│  Event[]         │  Layer 1 — normalized stream
└────────┬─────────┘
         │ compress
         ▼
┌──────────────────┐
│  RunGraph        │  Layer 2 — nodes + edges for UI
└──────────────────┘
```

---

## 4. Layer 0 — `SessionRef`

Enough to list sessions without full parse (can upgrade after parse).

```ts
type ToolKind = "codex";

interface SessionRef {
  tool: ToolKind;
  session_id: string;          // uuid from session_meta.id (or filename)
  rollout_path: string;        // absolute path to jsonl
  cwd: string | null;
  branch: string | null;
  git_commit: string | null;
  title: string | null;        // first user message, one line, ≤120 chars
  source: string | null;       // "cli" | "vscode" | object/string as stored
  originator: string | null;   // e.g. "Codex Desktop"
  thread_source: "user" | "subagent" | "unknown";
  parent_session_id: string | null;  // forked_from_id / parent_thread_id
  agent_nickname: string | null;
  agent_path: string | null;   // e.g. /root/repo_hardware_audit
  started_at: string | null;   // ISO
  updated_at: string | null;   // ISO (last event or mtime)
  duration_ms: number | null;
  // Filled after parse / cheap scan:
  user_message_count: number | null;
  tool_call_count: number | null;
  child_session_ids: string[];
  warnings: Warning[];
}
```

**Listing rule (v1):** scan `~/.codex/sessions/**/rollout-*.jsonl`, read first `session_meta` + optionally first `user_message` for title. Full graph parse on open (or background after list).

---

## 5. Layer 1 — `Event`

Canonical stream. UI does not render this directly (except debug mode).

```ts
type EventKind =
  | "session_meta"
  | "user_message"
  | "agent_message"
  | "reasoning"
  | "tool_call"
  | "tool_result"
  | "plan_update"
  | "task_start"
  | "task_end"
  | "subagent_start"
  | "subagent_progress"  // optional later
  | "subagent_end"       // when observable
  | "compact"
  | "turn_abort"
  | "unknown";

type EventStatus = "ok" | "failed" | "unknown" | "aborted";

interface Event {
  id: string;                 // stable: hash(session_id + seq) or seq-based
  seq: number;                // 0..n-1 order in file
  ts: string;                 // ISO timestamp from record
  session_id: string;
  kind: EventKind;

  // Optional correlation
  turn_id: string | null;     // from task_* / turn_context when present
  call_id: string | null;     // pairs tool_call ↔ tool_result
  parent_session_id: string | null;

  // Display / graph helpers (short only)
  title: string;              // ≤120 chars, one line
  status: EventStatus;

  // Structured crumbs (no huge blobs)
  tool_family: string | null; // command | patch | plan | spawn_agent | …
  tool_raw: string | null;    // original name
  command: string | null;     // for command family
  files: string[];            // paths touched (patch)
  exit_code: number | null;
  plan_steps: PlanStep[] | null;
  child_session_id: string | null;
  agent_path: string | null;

  // Provenance for detail panel
  source: {
    record_type: string;      // top-level type
    payload_type: string | null; // e.g. event_msg.type / response_item.type
    byte_offset?: number;     // optional optimization
  };

  // Full text only when small; else null and load from source on demand
  text: string | null;        // capped, e.g. ≤ 2–4 KB
}
```

```ts
interface PlanStep {
  id: string;                 // stable within plan snapshot (index or hash of text)
  step: string;
  status: "pending" | "in_progress" | "completed" | "cancelled" | "unknown";
}

interface Warning {
  code: string;
  message: string;
  seq?: number;
}
```

### 5.1 Codex → Event mapping

| Codex record | → Event(s) |
|--------------|------------|
| `session_meta` | one `session_meta` |
| `event_msg` / `user_message` | `user_message` (title = first line) |
| `event_msg` / `agent_message` | `agent_message` |
| `event_msg` / `agent_reasoning` | `reasoning` (title = first markdown heading or first line) |
| `event_msg` / `task_started` | `task_start` + `turn_id` |
| `event_msg` / `task_complete` | `task_end` + duration + optional last message as `text` |
| `event_msg` / `turn_aborted` | `turn_abort` |
| `event_msg` / `context_compacted` | `compact` |
| `event_msg` / `sub_agent_activity` kind=started | `subagent_start` |
| `event_msg` / `token_count` | **drop** |
| `response_item` / `function_call` or `custom_tool_call` | `tool_call` or specialized (`plan_update` if plan) |
| matching `*_output` | `tool_result` (status from exit_code / status field) |
| `response_item` / `reasoning` | optional extra `reasoning` if not already in event_msg |
| `response_item` / `message` role developer/system | **drop** (prompt chrome) |
| `compacted` | `compact` |
| `turn_context` | no event (or attach meta to current turn in builder only) |

### 5.2 Extractors

**Commands**  
From tool arguments JSON: `command` | `cmd` | `shell_command` | string body.

**Patches**  
Parse `apply_patch` input for lines like:

```text
*** Update File: path/to/file.py
*** Add File: ...
*** Delete File: ...
```

Collect unique paths into `files`.

**Plans**  
`update_plan` arguments:

```json
{
  "explanation": "…",
  "plan": [
    { "step": "…", "status": "in_progress" }
  ]
}
```

→ `kind: plan_update`, `plan_steps: […]`, `title: explanation` or first step.

**Spawn agent**  
`spawn_agent` arguments may include `task_name`.  
Pair with `sub_agent_activity.agent_thread_id` near the same timestamp for `child_session_id`.

**Success/failure**

| Signal | status |
|--------|--------|
| `exit_code === 0` | `ok` |
| `exit_code !== 0` | `failed` |
| `status: completed` / ok-ish output without code | `ok` or `unknown` |
| missing output | `unknown` |
| `turn_aborted` | `aborted` |

v1: do **not** parse pytest failure text beyond exit code (nice-to-have later).

---

## 6. Layer 2 — `RunGraph`

What the UI draws.

```ts
type NodeKind =
  | "goal"          // session-level primary ask
  | "turn"          // one user steer → agent work unit
  | "plan_step"     // from update_plan spine
  | "explore"       // compressed reads/search/list
  | "edit"          // compressed patches
  | "command"       // notable single command (or small group)
  | "verify"        // test/build/lint group
  | "subagent"      // branch to child session
  | "outcome"       // agent message closing a turn / session
  | "compact"       // memory seam marker
  | "cluster";      // generic fallback compression

type NodeStatus =
  | "active"
  | "done"
  | "failed"
  | "abandoned"
  | "unknown";

type EdgeType =
  | "sequence"      // main spine order
  | "child_of"      // explore/edit under a turn or plan_step
  | "spawned"       // turn → subagent
  | "retry_of";     // optional: later edit after failed verify

interface GraphNode {
  id: string;
  kind: NodeKind;
  title: string;              // ≤ 80 chars for canvas
  status: NodeStatus;
  ts_start: string;
  ts_end: string | null;

  // Metrics for badges
  metrics: {
    event_count: number;
    tool_calls: number;
    files_changed: number;
    commands: number;
    failed_commands: number;
    duration_ms: number | null;
  };

  // Detail panel (ids into Event stream)
  event_ids: string[];
  files: string[];            // union, capped (e.g. 20) + overflow count
  files_overflow: number;
  sample_commands: string[];  // ≤ 3 short strings
  summary_text: string | null; // agent outcome snippet, ≤ 500 chars

  // Branching
  child_session_id: string | null;

  // Debug / trust
  confidence: "high" | "medium" | "low";
}

interface GraphEdge {
  id: string;
  from: string;
  to: string;
  type: EdgeType;
}

interface RunGraph {
  schema_version: 1;
  session: SessionRef;
  nodes: GraphNode[];
  edges: GraphEdge[];
  // Spine order for simple layouts without full graph layout:
  spine_node_ids: string[];
  stats: {
    raw_event_count: number;
    normalized_event_count: number;
    node_count: number;
    turn_count: number;
    subagent_count: number;
    files_touched: number;
    compact_count: number;
  };
  warnings: Warning[];
}
```

### 6.1 Layout semantics (for UI authors)

- **`spine_node_ids`**: vertical or horizontal primary path the user scans first.
- **Default spine composition:**
  1. If any `plan_update` events exist → spine = `goal` + every distinct plan period in sequence, with uncovered tool turns kept between periods.
  2. Else → spine = `goal` + `turn` nodes in order (+ nested children via `child_of`).
- **Children** of a turn/plan_step: `explore` / `edit` / `verify` / `command` / `subagent`.
- **Subagent nodes** on the spine (or as children) use edge type `spawned`; opening them loads another `RunGraph` for `child_session_id`.

---

## 7. Graph build algorithm (v1)

Input: `Event[]` sorted by `seq`.  
Output: `RunGraph`.

### Step A — Session header

From first `session_meta` + file bounds → fill `SessionRef` times, cwd, git, parent links.

### Step B — Segment turns

Preferred order:

1. If any `task_start`/`task_end` pairs exist with `turn_id`, each pair is a **Turn** window.  
2. Else split on `user_message` events: turn *i* = user message *i* → events until user message *i+1* (exclusive).

Each turn creates a candidate **turn** node (may later be replaced/dominated by plan spine).

**Note:** Some rollouts replay or batch timestamps oddly; always segment by **seq order**, not wall clock alone.

### Step C — Plan spine (if present)

Collect all `plan_update` events and split unrelated snapshots into plan periods.
Within each period, build from the latest snapshot that contains the fullest
step list and track status transitions over time for badges.

- Create `plan_step` nodes (one per step text).  
- Map events between plan updates onto steps when a step is `in_progress` (time overlap heuristic).  
- Soft-match rewritten plan titles (token Jaccard / shared distinctive tokens) so a later
  `update_plan` with different wording continues the same spine station’s work window.
- Empty `plan_update` payloads (zero steps) are ignored for spine selection and window boundaries.
- A later unrelated plan cannot replace earlier plan stations, tools, or subagents.
- Tool work outside an active plan window remains visible as a turn station.
- If a final verification step jumps from pending straight to completed, a
  trailing consecutive block of test/build commands before that snapshot is
  attached to the final step. Edits, exploration, and later work are excluded.
- When plans exist, only uncovered turns remain on the main spine.

### Step D — Compress tools inside each turn (or plan step)

Walk tool_call/tool_result pairs inside the window:

| Pattern | Emit node |
|---------|-----------|
| ≥1 consecutive read/search/list-like commands (`sed`, `rg`, `cat`, `ls`, `find`, `head`, …) | single `explore` |
| ≥1 consecutive `patch` tools | single `edit` (union files) |
| commands matching test/build/lint heuristics | `verify` (status failed if any exit ≠ 0) |
| `spawn_agent` / `subagent_start` | `subagent` |
| other command bursts | `command` or merge into explore if soft |
| lone notable command (ssh, migrate, docker, …) | keep as own `command` |

**Heuristics (v1, tunable):**

```text
VERIFY_RE  = pytest|unittest|cargo test|npm test|pnpm test|jest|vitest|go test|make test|ninja|cmake --build|tsc\b|eslint|ruff|mypy
EXPLORE_RE = \b(ls|sed|rg|grep|find|cat|head|tail|wc|file|stat|tree|bat)\b|sed -n
```

**Caps:**

- Max **6** direct child nodes for routine work before merging overflow into a
  generic `cluster`; subagent and failed branches always remain direct children.
- Max **40** nodes total: if over, merge oldest pure `explore` nodes first.

### Step E — Outcomes

- Last `agent_message` in a turn → `outcome` child or set `summary_text` on the turn.  
- Prefer `task_end.text` when present (often a clean summary).  
- Session-level final outcome = last turn’s outcome.

### Step F — Compaction markers

Each `compact` event → small `compact` node on spine (or badge on nearest turn). High confidence marker; no children.

### Step G — Edges

- Spine nodes: `sequence` in time order.  
- Compression nodes: `child_of` parent turn/plan_step.  
- Subagents: `spawned` from the turn/plan_step active at start.  
- Optional `retry_of`: if `verify` failed and a later `edit` exists in same turn → edge edit `retry_of` previous edit (medium confidence).

### Step H — Goal node

`goal` title = first real `user_message` (skip empty / pure meta if needed).  
`sequence` into first turn/plan_step.

### Step I — Stats + warnings

Populate `stats`, attach parse warnings (`unknown_tool`, `unpaired_call`, `missing_child_rollout`, …).

---

## 8. Detail panel contract

Clicking a node shows:

| Field | Source |
|-------|--------|
| Title, kind, status, time range | node |
| Files | node.files |
| Commands | node.sample_commands + optional expand from events |
| Summary | node.summary_text |
| Raw events | list titles of `event_ids` (lazy-load full text) |

Never paste entire multi‑MB tool outputs into the graph JSON.

---

## 9. Worked example A — Long single-thread session

**Synthetic source:**
`rollout-2026-01-01T09-00-00-00000000-0000-4000-8000-000000000001.jsonl`

### 9.1 Raw facts

| Field | Value |
|-------|--------|
| session_id | `00000000-0000-4000-8000-000000000001` |
| cwd | `/home/example/sample-project` |
| branch | `feat/sample-improvements` |
| source | vscode / Codex Desktop |
| span | `2026-02-09T13:59` → `2026-02-10T00:46` (~11h) |
| user_messages | **41** |
| agent_messages | 56 |
| reasoning blurbs | 368 |
| tool calls | **560** (411 exec, 129 apply_patch, …) |
| update_plan | **0** |
| subagents | **0** |
| compacts | **2** |
| top files | `worker.py`, `cli.py`, `server.py`, `tracker.py`, tests, … |

This is the **common hard case**: long collaborative session, no formal plan tool, no subagents — pure **turn spine + compression**.

### 9.2 Layer 0 excerpt

```json
{
  "tool": "codex",
  "session_id": "00000000-0000-4000-8000-000000000001",
  "cwd": "/home/example/sample-project",
  "branch": "feat/sample-improvements",
  "title": "Improve event tracking and add regression coverage",
  "thread_source": "user",
  "parent_session_id": null,
  "started_at": "2026-02-09T13:59:04.551Z",
  "updated_at": "2026-02-10T00:46:14.495Z",
  "user_message_count": 41,
  "tool_call_count": 560,
  "child_session_ids": []
}
```

### 9.3 Layer 1 samples (illustrative)

```text
seq  …  kind            title
0       session_meta    sample-project @ feat/sample-improvements
12      user_message    Improve event tracking and add regression coverage
13      reasoning       Understanding project requirements
14      tool_call       command: ls
15      tool_result     ok
16      tool_call       command: sed -n '1,200p' README.md
…
80      agent_message   (answer about tracking approach)
95      user_message    Given very sparse or no training data…
…
400     user_message    PLEASE IMPLEMENT THIS PLAN: # Improve Tracking…
410     tool_call       patch: ppc/tracking/tracker.py
411     tool_result     ok
…
900     compact         context compacted
…
1200    user_message    Traceback … (runtime error paste)
1210    tool_call       patch: ppc/api/server.py
1211    verify-ish      pytest / run command failed|ok
…
```

### 9.4 Layer 2 — compressed run map (what we want to show)

With 41 user messages, we do **not** show 41 fat turns if each is tiny Q&A — but we **do** keep user steers as spine nodes. v1 can show all turns collapsed to title-only, expanding children on click. For a “highlight map,” optional merge of consecutive low-tool turns into one `cluster` (later). Below is a **readable subset** of the spine (~20 nodes), not the full 41.

```text
[goal] Explore special-car tracking (camera fleet)
  │
  ├─[turn] Map problem space from docs/code          ~14:00
  │    ├─[explore] README, algorithms, ppc/tracking/*
  │    └─[outcome] Explain current tracker approach
  │
  ├─[turn] Sparse data / synthetic training?         ~14:07
  │    └─[outcome] Training strategy advice
  │
  ├─[turn] No real camera images of targets          ~14:18
  ├─[turn] Train on whole car vs roof cameras?       ~14:33
  ├─[turn] Crop DSLR reference images?               ~14:35
  │
  ├─[turn] Debug mine-by-reference CLI               ~14:59
  │    ├─[explore] dataset tooling
  │    └─[command] reproduce mine-by-reference
  │
  ├─[turn] SFTP copied dirs but not images           ~15:02
  ├─[turn] Run mining on yolo_cropped                ~15:09
  ├─[turn] How to get CLIP?                          ~15:13
  ├─[turn] Mining progress / candidates written      ~15:23
  ├─[turn] Simple image viewer workflow              ~15:26
  ├─[turn] False positives in candidates             ~15:31
  │    └─[explore]+[outcome] diagnose similarity search
  │
  ├─[turn] End-to-end flow from crops → targets      ~16:13
  ├─[turn] No targets found — next strategy          ~16:47
  ├─[turn] Adjust mining commands                    ~17:54–18:22
  │    └─[edit] dataset / CLI fixes (files…)
  │
  ├─[compact] context compacted                      ~evening
  │
  ├─[turn] Improve tracking process                  ~22:43
  ├─[turn] IMPLEMENT tracking plan                   ~22:47
  │    ├─[edit] tracker.py, worker.py, server.py, …
  │    └─[verify] tests (ok/fail badges)
  │
  ├─[turn] Code review passes → implement fixes      ~22:58–23:47
  │    └─[edit] P0/P1 findings
  │
  ├─[turn] Update markdown to match code             ~23:27
  │    └─[edit] IMPLEMENTATION.md, …
  │
  ├─[turn] Test random target in HTML UI             ~23:55
  │    ├─[command] ppc track …
  │    └─[verify] traceback → failed
  │
  ├─[turn] Fix server exception                      ~00:00
  │    └─[edit] api/server.py  [retry after fail]
  │
  ├─[turn] Random-track-from-camera mode             ~00:06
  │    └─[edit] server + tracking wiring
  │
  ├─[turn] Debug “no detections for camera”          ~00:35
  ├─[turn] Vision loop too hot / CLIP missing        ~00:39–00:42
  │
  └─[outcome] Session last guidance on CLIP + detector
```

**Counts after compression (target):**  
~40 spine turns max shown; children only for turns with tools; total nodes ideally ≤ 40–60 if all turns listed as slim rows, or ≤ 40 if low-signal Q&A turns are title-only without children.

**Why this is already valuable:**  
11 hours and 560 tools become a **story of user intent** (data → mining → tracking implementation → UI test → firefight), not a wall of `sed`/`rg`.

### 9.5 Example node JSON (one turn)

```json
{
  "id": "turn_20",
  "kind": "turn",
  "title": "Implement high-precision tracking plan",
  "status": "done",
  "ts_start": "2026-02-09T22:47:35.604Z",
  "ts_end": "2026-02-09T22:58:00.000Z",
  "metrics": {
    "event_count": 80,
    "tool_calls": 40,
    "files_changed": 8,
    "commands": 15,
    "failed_commands": 1,
    "duration_ms": 624000
  },
  "event_ids": ["e_401", "e_402", "e_410"],
  "files": [
    "ppc/tracking/tracker.py",
    "ppc/tracking/worker.py",
    "ppc/api/server.py"
  ],
  "files_overflow": 5,
  "sample_commands": ["python3 -m pytest tests/test_tracker_lifecycle.py"],
  "summary_text": null,
  "child_session_id": null,
  "confidence": "high"
}
```

```json
{
  "id": "edit_20a",
  "kind": "edit",
  "title": "Edited 8 tracking/API files",
  "status": "done",
  "ts_start": "2026-02-09T22:48:00Z",
  "ts_end": "2026-02-09T22:55:00Z",
  "metrics": {
    "event_count": 24,
    "tool_calls": 12,
    "files_changed": 8,
    "commands": 0,
    "failed_commands": 0,
    "duration_ms": null
  },
  "event_ids": ["e_410", "e_412"],
  "files": ["ppc/tracking/tracker.py", "ppc/tracking/worker.py"],
  "files_overflow": 6,
  "sample_commands": [],
  "summary_text": null,
  "child_session_id": null,
  "confidence": "high"
}
```

```json
{
  "id": "edge_t20_edit",
  "from": "turn_20",
  "to": "edit_20a",
  "type": "child_of"
}
```

---

## 10. Worked example B — Multi-agent (true tree)

**Real source (structural):** multi-agent learning-plan session under `vllm-kv-cache-lab` (July 2026 family of rollouts).

### 10.1 Raw facts (parent)

| Field | Value |
|-------|--------|
| thread_source | `user` |
| user_messages | 16 (some near-simultaneous in log) |
| spawn_agent | `repo_hardware_audit`, `current_stack_research`, `curriculum_nsight` |
| sub_agent_activity | matching `agent_thread_id`s, kind `started` |
| task_start/complete | present with `duration_ms` and `last_agent_message` |
| apply_patch | may be low; lots of `exec` |

Child rollouts exist as separate `rollout-*.jsonl` files with:

- `thread_source: "subagent"` (when set)  
- `forked_from_id` / `parent_thread_id`  
- `agent_nickname`, `agent_path`

### 10.2 Target graph

```text
[goal] Create whole-stack LLM inference learning plan
  │
  ├─[turn] Draft hardware-specific curriculum
  │    ├─[subagent] repo_hardware_audit     ──spawned──► child graph
  │    ├─[subagent] current_stack_research  ──spawned──► child graph
  │    ├─[subagent] curriculum_nsight       ──spawned──► child graph
  │    └─[outcome] LEARNING_PLAN.md created (task_complete summary)
  │
  ├─[turn] Guide checkpoint 1 (baseline)
  │    └─[outcome] instructions for unittest + benchmark
  │
  ├─[turn] Nsight / CUDA events Q&A
  │    └─[outcome] …
  │
  └─[turn] SSH host change / continue implementation
       └─[command] ssh … | [edit] …
```

### 10.3 Subagent node

```json
{
  "id": "sub_repo_hardware_audit",
  "kind": "subagent",
  "title": "repo_hardware_audit",
  "status": "done",
  "ts_start": "2026-07-16T02:35:42.030Z",
  "ts_end": null,
  "metrics": {
    "event_count": 1,
    "tool_calls": 1,
    "files_changed": 0,
    "commands": 0,
    "failed_commands": 0,
    "duration_ms": null
  },
  "event_ids": ["e_spawn_1", "e_sub_start_1"],
  "files": [],
  "files_overflow": 0,
  "sample_commands": [],
  "summary_text": null,
  "child_session_id": "00000000-0000-4000-8000-000000000002",
  "confidence": "high"
}
```

```json
{
  "id": "edge_spawn_1",
  "from": "turn_0",
  "to": "sub_repo_hardware_audit",
  "type": "spawned"
}
```

**Child graph:** run the same pipeline on the child rollout path. UI: expand in-place or push navigation stack.

### 10.4 Plan tool variant (when present)

Another session shape (from historical `update_plan` usage):

```text
[goal] …
  ├─[plan_step] Audit workspace…          status=completed
  │    └─[explore] …
  ├─[plan_step] Research stack…           status=completed
  │    └─[subagent] …
  └─[plan_step] Write curriculum…         status=in_progress
       └─[edit] LEARNING_PLAN.md
```

Prefer this over turn spine when `plan_update` events exist.

---

## 11. Non-goals (v1)

- Claude / Cursor adapters  
- LLM-written phase labels (“debugging flaky auth”)  
- Inferring strategy trees without subagents or plan tools  
- Live partial-JSONL tailing (v1.5)  
- Pixel / voxel presentation  
- Uploading sessions anywhere  

---

## 12. Test fixtures (for when we code)

Suggested golden files (copy into repo fixtures, redact secrets if needed):

| Fixture | Why |
|---------|-----|
| Short Q&A, few tools | turn spine only |
| Long implement session (parking-cars-like) | compression pressure, no plan |
| Session with `update_plan` | plan spine |
| Parent + 1–3 subagent rollouts | `spawned` edges |
| Session with `compacted` | seam markers |
| Unpaired tool_call | warning path |

Assert: node_count ≤ 40 (or documented exception), spine non-empty, every `spawned` edge has `child_session_id` or a warning.

---

## 13. Open decisions (locked defaults)

| Topic | Default for v1 |
|-------|----------------|
| Spine | Plan steps if any `plan_update`, else user turns |
| Max nodes | Soft cap 40; merge explores first |
| Turn listing | Keep all user turns as slim spine nodes; children only if tools ≥ 1 |
| Failure | Non-zero exit_code only |
| Subagents | Nested node + load child graph on demand |
| Missing child rollout | Node stays, warning `missing_child_rollout` |
| Reasoning events | Use for titles inside explore/edit if no better text; don’t create one node per reasoning blurb |
| token_count | Drop always |

---

## 14. Implementation order (when we leave the doc)

1. **Codex inventory** — list `SessionRef` from `~/.codex/sessions`  
2. **JSONL → Event[]** parser + normalize tool families  
3. **Event[] → RunGraph** builder with caps  
4. **CLI dump** (`--json` graph for a rollout path) for debugging  
5. **Mac menu bar** list + map view bound to `RunGraph`  

No UI framework choice is required to validate steps 1–4.

---

## 15. One-sentence summary

**A Codex run graph is a compressed, deterministic map whose spine is plan steps or user turns, whose buds are explore/edit/verify clusters, and whose only true branches are subagent sessions.**
