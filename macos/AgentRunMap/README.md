# Agent Run Map for macOS

SwiftUI menu-bar app that lists Codex sessions and shows a navigable run graph.

## What you get

| Piece | Behavior |
|-------|----------|
| **Menu bar icon** | Click → session list popover (~380×460) |
| **Session row** | Opens the **Run Map** window and loads that rollout |
| **Main window** | Sidebar sessions + visual metro map/outline toggle + node detail |
| **Data** | Shells out to `scripts/codex_run_graph.py --json` |

Sandbox is **off** so the app can read `~/.codex` and run `python3`.

## Requirements

- macOS 14+
- Xcode 16+
- Python 3.10+ on PATH (pyenv/homebrew fine when launched from Terminal/Xcode; Finder launches get an expanded PATH)

## Open & run

```bash
open macos/AgentRunMap/AgentRunMap.xcodeproj
```

In Xcode: select scheme **AgentRunMap** → **Run** (⌘R).

Or from the repo root:

```bash
xcodebuild -project macos/AgentRunMap/AgentRunMap.xcodeproj \
  -scheme AgentRunMap \
  -configuration Debug \
  build
```

Run the graph-parser regression tests from the repo root:

```bash
python3 -m unittest discover -s tests -v
```

## AI-agent Markdown export

Export the latest substantial run as a compact Markdown handoff:

```bash
python3 scripts/codex_run_graph.py --markdown --output run-handoff.md
```

Export a specific rollout with every conversational turn and without middle-turn elision:

```bash
python3 scripts/codex_run_graph.py /path/to/rollout.jsonl \
  --markdown --full --all -o run-handoff.md
```

Without `--output`, Markdown is written to stdout. The export includes the goal,
session metadata, execution narrative, files, representative commands, outcomes,
subagents, and bounded failure evidence. Hidden reasoning and unbounded raw logs
are intentionally excluded.

## How the graph is loaded

1. App uses the bundled `codex_run_graph.py`, walks up from the Swift source path during development, or uses an explicit override.
2. List: `python3 codex_run_graph.py --list --json`
3. Map: `python3 codex_run_graph.py <rollout.jsonl> --json` (highlights on; toggle **Full turns** for `--full`)

## Metro map prototype

The default center view translates the graph JSON into a deterministic transit map:

- dark vertical route: chronological goal/turn spine
- hollow station: ordinary turn
- double-ring station: evidence-backed pivot
- gray route ending in ×: failed child cluster
- gray route ending in a hollow station: explicit subagent
- lighter gray branches: representative explore/edit/verify/command phases inside a turn
- solid endpoints: session goal and final visible outcome

Click a station to show its existing node details in the inspector. Use the
**Metro / Outline / Disk** switch to compare topology with the source graph, or
review what the run left on disk.

### Disk filmstrip

The **Disk** center view answers “what did this leave behind?”:

- Chronological **apply_patch** touches (add / update / delete) with path filters
- Group **by time** or **by file**
- Select a touch → patch hunks (green/red) from the retained tool I/O
- **Reveal** opens the file in Finder; inspector **Disk changes** lists touches for the selected station

The graph JSON includes a `disk` index (`touches`, `files`, op counts) built by
`scripts/codex_run_graph.py`. Markdown export adds a **Files changed on disk** section.

### Agent actions (resume / fork)

From the map header, inspector **Agent actions**, or context menus on stations /
session rows:

| Action | Behavior |
|--------|----------|
| **Resume** | Opens the preferred terminal with `codex resume <session_id>` in the session `cwd` |
| **Fork** | Same with `codex fork` (new thread, full history) |
| **Fork from here** | Tries experimental app-server `thread/fork` + `lastTurnId` for a mid-run branch; on failure, full fork + station Markdown on the clipboard |
| **Copy station handoff** | Scoped Markdown (prefix of the spine + focus evidence) for any agent |
| **Reveal rollout** | Selects the JSONL in Finder |

Subagent (purple) stations target the **child** session id. Forks change
**conversation history only** — the working tree is not rewound.

Choose a terminal in **Settings → Terminal**. Automatic mode uses Kitty when it is
currently running and otherwise falls back to Terminal.app. You can also explicitly
choose Terminal.app, Kitty, the default shell-script handler, or a custom macOS app
that supports opening `.command` files.

Kitty launches Codex directly. Terminal.app and document-handler launches use a
private temporary `.command` script. When the Codex session exits, the temporary
Terminal.app window closes automatically; on a command failure it stays open until
you press Return so the error remains readable.

Requires a local Codex CLI install. Homebrew is **not** required — any of these work:

```bash
# Official installer (→ ~/.local/bin/codex)
curl -fsSL https://chatgpt.com/codex/install.sh | sh

# npm (nvm / fnm / volta / system node all fine)
npm install -g @openai/codex

# Homebrew cask (optional)
brew install --cask codex
```

The app resolves the binary via: UserDefaults override → `CODEX_CLI` env → known install
locations (`~/.local/bin`, npm/nvm/fnm/volta/asdf prefixes, Homebrew) → login-shell
`command -v codex` → bare `codex` for Terminal (which loads your shell profile).

```bash
defaults write local.AgentRunMap CodexCLIPath "/full/path/to/codex"
# or
export CODEX_CLI="/full/path/to/codex"
```

### Better titles (button)

Map header **Better titles** runs your local **Codex CLI** (no separate API key):

```bash
codex exec -m gpt-5.4-mini --ephemeral --output-schema … -o titles.json - < prompt.txt
```

Uses the same ChatGPT/Codex login as `codex login`. Same multi-install discovery as agent actions.

This optional action asks once per open session, then sends sanitized station
labels, kind/status, tool counts, and file basenames to the service configured
by Codex CLI. Commands, summaries, session IDs, full paths, and tool I/O stay
local. The subprocess runs from an isolated temporary directory, ignores user
config, disables local/web tools, uses low reasoning, and receives the prompt
over stdin. Unchanged stations reuse cached titles, so repeat runs are smaller.

Cached at:

`~/Library/Application Support/AgentRunMap/title-cache/<session_id>.json`

**Clear titles** drops the cache for the open session and restores heuristic titles.

Optional path overrides are the same as for agent actions (`CodexCLIPath` / `CODEX_CLI`).

### Override script path

```bash
defaults write local.AgentRunMap GraphScriptPath "/absolute/path/to/codex_run_graph.py"
# or
export AGENT_RUN_MAP_SCRIPT="/absolute/path/to/codex_run_graph.py"
```


## Layout to iterate on

```
popover  →  radar (recent sessions)
window   →  map (outline + detail)
python   →  graph brain (same as terminal prototype)
```

Keep graph compression in Python until the UI feels right; then optionally port the parser to Swift.

See the repository's root [README](../../README.md) for privacy, contribution,
security, and license information.
