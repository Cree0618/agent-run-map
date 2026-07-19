# Contributing

Thanks for helping improve Agent Run Map. Small, focused changes with a clear
user outcome are easiest to review.

## Before opening a change

1. Search existing issues and pull requests for related work.
2. For a large feature or schema change, open a proposal first so the data
   contract and UI direction can be discussed before implementation.
3. Never attach a real rollout without reviewing and redacting it. Prefer a
   minimal synthetic JSONL fixture in a test.

## Development setup

The CLI requires Python 3.10 or newer and has no external dependencies. The app
requires macOS 14 or newer and Xcode 16 or newer.

Run the parser checks:

```bash
python3 -m unittest discover -s tests -v
python3 -m py_compile scripts/codex_run_graph.py
```

Build the app without signing:

```bash
xcodebuild \
  -project macos/AgentRunMap/AgentRunMap.xcodeproj \
  -scheme AgentRunMap \
  -configuration Debug \
  -derivedDataPath /tmp/AgentRunMap-DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  build
```

## Change guidelines

- Keep the Python runtime dependency-free unless a dependency has a clear,
  documented benefit.
- Keep parsing and graph compression deterministic by default.
- Treat unknown or malformed rollout records as recoverable input when safe.
- Cap text copied into graph payloads; do not duplicate unbounded raw logs.
- Add a regression test for parser fixes and new record variants.
- Keep UI work compatible with the deployment target in the Xcode project.
- Document privacy or network behavior whenever a feature moves local data.

## Pull requests

Describe the problem, the chosen behavior, and the validation you ran. Include
screenshots for visual changes, but ensure screenshots contain no private
session data. By contributing, you agree that your contribution is licensed
under the repository's MIT License.
