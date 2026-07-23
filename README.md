# Agent Run Map

Agent Run Map is a local-first macOS menu-bar app that turns Codex rollout logs
into a navigable metro map. It compresses long agent sessions into goals, turns,
edits, checks, failures, and subagent branches while keeping the underlying tool
evidence available in an inspector.

The repository also includes a dependency-free Python CLI for rendering a
rollout as a terminal tree, JSON payload, or bounded Markdown handoff.

> **Project status:** source-beta candidate (`0.1.0`). The parser and source
> build are usable for public testing, but there is no signed/notarized binary
> release yet and the Codex rollout format is not a stable public contract.

## Highlights

- Menu-bar session browser backed by `~/.codex/sessions`
- Metro and outline views for compressed execution history
- Failure-path highlighting and time-scaled station spacing
- Drill-down into tool I/O and child-agent sessions
- Live-tail updates and in-progress badges for the open Codex session
- **Agent actions:** resume / fork Codex in Terminal from a session or station; mid-run “fork from here”; station-scoped Markdown handoffs
- Deterministic Markdown export for handoffs and postmortems
- Optional AI-generated station titles through the user's Codex CLI login

## Privacy and trust

Codex rollout files can contain prompts, command output, absolute paths,
proprietary source excerpts, and credentials accidentally printed by tools.
Treat rollouts and generated exports as sensitive unless you have reviewed and
redacted them.

The normal parser and app views run locally. For each session, the optional
**Better titles** action asks before sending sanitized station labels, station
kind/status, tool counts, and file basenames to the service configured by Codex
CLI. Commands, summaries, session IDs, full paths, and tool I/O stay local. The
subprocess ignores user config, has local/web tools disabled, runs from an
isolated temporary directory, and reuses cached titles for unchanged stations.

The macOS app is intentionally not sandboxed because it must read `~/.codex` and
launch the bundled Python parser. Resume and Fork deliberately launch an
external Codex process after an explicit click. Review these tradeoffs before
distributing a binary.

## Requirements

- macOS 14 or newer
- Xcode 16 or newer
- Python 3.10 or newer on `PATH`
- Optional: a current, authenticated Codex CLI for the Better titles action and agent actions (resume/fork).
  Any install works: official `install.sh` (`~/.local/bin`), `npm i -g @openai/codex`, or Homebrew cask — not Homebrew-only.

The Python CLI has no third-party runtime dependencies.

Public beta testers should read [Beta testing](docs/beta-testing.md) before
reporting a problem, especially the guidance about redacting rollout data.

## Run the app from source

Clone the repository with GitHub's **Code** button, enter the checkout, then run:

```bash
./scripts/build_and_run.sh
```

The helper performs an unsigned Debug build in a temporary Derived Data folder
and opens the locally built app. To work in Xcode instead:

```bash
open macos/AgentRunMap/AgentRunMap.xcodeproj
```

Select the **AgentRunMap** scheme in Xcode and press **Run**. For a command-line
build:

```bash
xcodebuild \
  -project macos/AgentRunMap/AgentRunMap.xcodeproj \
  -scheme AgentRunMap \
  -configuration Debug \
  -derivedDataPath /tmp/AgentRunMap-DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  build
```

The parser is copied into the app bundle by the Xcode project. During source
development, the app can also discover it by walking up from the source tree.
Set an explicit override when needed:

```bash
defaults write local.AgentRunMap GraphScriptPath "/absolute/path/to/codex_run_graph.py"
```

## Use the CLI

List recent sessions:

```bash
python3 scripts/codex_run_graph.py --list
```

The macOS app checks recent sessions every two seconds. New chats and subagents
appear without a manual refresh, and every running row shows a live indicator.

Render the latest substantial session in the terminal:

```bash
python3 scripts/codex_run_graph.py
```

Export a reviewed session as Markdown:

```bash
python3 scripts/codex_run_graph.py /path/to/rollout.jsonl \
  --markdown --output run-handoff.md
```

Run `python3 scripts/codex_run_graph.py --help` for JSON output, filtering, and
turn-limit options.

## Validate a change

```bash
python3 -m unittest discover -s tests -v
python3 -m py_compile scripts/codex_run_graph.py
plutil -lint macos/AgentRunMap/AgentRunMap/Info.plist
```

Then run the unsigned Xcode build shown above. Pull requests run the Python test
matrix and macOS build automatically in GitHub Actions.

## Repository map

- `scripts/codex_run_graph.py` — rollout normalization, compression, and export
- `tests/` — parser regression tests built from synthetic rollouts
- `macos/AgentRunMap/` — SwiftUI menu-bar app and Xcode project
- `docs/codex-run-graph-schema.md` — parser/UI contract and design principles
- `docs/feature-roadmap-exploration.md` — prioritized product opportunities

## Known limitations

- Session discovery currently covers active `~/.codex/sessions` rollouts, not
  every archived or remote source.
- The parser follows an evolving, reverse-engineered rollout schema and fails
  soft on many unknown records; new Codex versions may require adapters.
- Tool I/O is capped for display, but displayed content is not automatically
  secret-redacted.
- There is no signed, notarized, auto-updating release pipeline yet.
- Swift logic does not yet have a dedicated unit-test target.

This beta is distributed as source code. Do not redistribute a locally built
`.app` as an official Agent Run Map binary: it is not Developer ID signed,
notarized, or covered by an update mechanism.

Contributions are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md). Please report
security and privacy issues using [SECURITY.md](SECURITY.md).

Before the first public push, complete the
[publishing checklist](docs/publishing-checklist.md), especially the clean
public-history and final private-CI checks.

## License

Released under the [MIT License](LICENSE).
