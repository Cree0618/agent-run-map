# Agent Run Map — Feature exploration

**Date:** 2026-07-16  
**Context:** Looking at the current UI and functions (session list, metro map, kind-colored work, collapsible inspector, drill-down, Better titles, markdown) — the app is already past “log viewer.” The high-leverage next features turn it into a **reasoning instrument** for long agent runs.

This shortlist is ordered by **value × uniqueness** for *this* project.

---

## Current surface (baseline)

| Area | What exists today |
|------|-------------------|
| Sessions | Menu bar + sidebar list; one-line titles; Codex-style fork numbers `(2)`, `(3)` |
| Map | Metro spine + work/subagent branches; kind-colored markers & plates; route insets |
| Inspector | User message / outcome (markdown, collapsible); tool counts; contained work / tool groups; drill + Back |
| Titles | Heuristic shorteners + optional Better titles via Codex CLI (cached) |
| Data | `scripts/codex_run_graph.py` → JSON graph from `~/.codex` rollouts |

---

## Tier 1 — Highest leverage

> **Status (2026-07-16):** Implemented in app + graph script — tool I/O on nodes, subagent open/parent back, Failures + Time scale map toggles, duration on stations/inspector.

### 1. Open tool I/O from a station

**Why:** Schema already says *store refs, not blobs*. The UI shows sample commands and tool counts, but the real “what happened?” lives in the JSONL tool results.

**Idea:** From a command / explore / verify row: **Show input / Show output** (or a split sheet). Stream or slice the rollout by event id / byte offset.

**Value:** Turns the map from a *summary* into a *debugger*. This is the missing half of the product.

---

### 2. Jump into subagent sessions

**Why:** The map already draws purple subagent spurs and nodes carry `child_session_id`.

**Idea:** Click a subagent station → open *that* child rollout in the same window (with Back to parent), or a second pane “parent / child”.

**Value:** Multi-agent runs become navigable trees, not disconnected files. Codex itself is weak at this; a clear product wedge.

---

### 3. Failure path highlight

**Why:** Failed verifies already have color / ×, but the *story* of recovery is what matters when reviewing a 200+ tool session.

**Idea:** Toggle **“Show failures & recoveries”**: dim everything except failed stations, the following edit/retry, and pivot double-rings. Optional dashed “retry” edges (sketched in `docs/codex-run-graph-schema.md`).

**Value:** Instant “where did it thrash?” for dense maps.

---

### 4. Time as a first-class axis

**Why:** The chrome shows `start ··· end` but the map is mostly topology, not duration.

**Idea:** Station spacing ∝ elapsed time *or* a scrubber that lights stations active in a time range. Hover: “this turn took 18m / 30 tools.”

**Value:** Separates “busy” turns from “thinking” turns; makes expensive loops obvious without reading every plate.

---

## Tier 2 — High delight, strong differentiation

### 5. Compare two sessions (diff map)

**Why:** The sidebar is full of near-duplicate titles / forks — perfect corpus for comparison.

**Idea:** Pick A/B → overlay spines, highlight only turns whose titles / files / commands differ. e.g. “Session (2) added Nsight path; session (3) fixed SSH.”

**Value:** Exactly the fork-numbering use case — *why* did fork N go better?

---

### 6. Live tail / “session in progress”

> **Status (2026-07-17):** Implemented for the open rollout. The app watches for
> file changes, re-parses without replacing the map with a loading state, and
> derives the Live badge from Codex task start/complete/abort boundaries.

**Why:** README and schema call this v1.5; the menu bar app is ideal for it.

**Idea:** Watch the open rollout file; re-parse on append; animate the newest station. Badge “● live” in the list.

**Value:** Use it *while* the agent runs, not only after. Becomes a cockpit, not only a postmortem.

---

### 7. “What changed on disk” filmstrip

**Why:** Edit stations already collect files; patches are the durable outcome of a run.

**Idea:** For edit nodes: list files with +/− stats; click → unified diff from `apply_patch` args (or git if available). Timeline of file touches across the spine.

**Value:** Answer “what did this session actually leave behind?” without leaving the app.

---

### 8. Narrative export

**Why:** Better titles + markdown outcomes + structure ≈ a postmortem already.

**Idea:** **Export as Markdown / Notion**: Goal → turns → key work → failures → final outcome. Optionally one Codex CLI pass to polish the story.

**Value:** Shareable artifact for learning logs / PRs / “what did the agent do for 2 hours?”

---

## Tier 3 — Polish that compounds

| Feature | Why it matters |
|--------|----------------|
| **Search / filter stations** | Large graphs — jump to “SSH”, “pytest”, failed only |
| **Keyboard map nav** | ↑↓ spine, ←→ branches, Enter detail, ⌘[ back (back already exists) |
| **Project grouping in sidebar** | Group by cwd instead of flat title soup |
| **Plan spine mode** | Prefer `update_plan` as main line when present (schema graph build) |
| **Token / cost rough stats** | If events expose usage, show per-turn burn |
| **Bookmark / pin stations** | Pin “the bad verify” for a review session |

---

## What *not* to prioritize yet

- Pretty but vague “AI insights” without grounding in events  
- Full IDE embed  
- Multi-provider (Claude) until Codex depth is excellent  
- 3D / fancy animation without time or failure semantics  

---

## Coherent product arc

If one narrative for the next few builds:

1. **Depth** — tool I/O + subagent jump (map → evidence)  
2. **Judgment** — failure/recovery mode + time density  
3. **Memory** — session compare + narrative export  
4. **Presence** — live tail  

That sequence matches existing design principles: compress aggressively, store refs, true branches only, then layer interpretation.

---

## Top 3 if only a few get built

1. **Tool I/O viewer from any work station**  
2. **Open child subagent session from purple branch**  
3. **Failure & recovery highlight mode**  

Those three make the map *answerable*: not just “what stations exist?” but “what failed, what did the subagent do, and what was the exact command output?”

---

## Related docs

- [`docs/codex-run-graph-schema.md`](./codex-run-graph-schema.md) — graph contract, non-goals, v1.5 notes  
- [`macos/AgentRunMap/README.md`](../macos/AgentRunMap/README.md) — app scaffold behavior  
---

## Next steps (optional)

- Sketch UX for tool I/O as a panel layout  
- Turn one Tier‑1 item into a concrete implementation / PR plan  
