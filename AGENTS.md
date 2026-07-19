# Repository Guidelines

## Project Structure & Module Organization

Agent Run Map combines a dependency-free Python parser with a native macOS app. `scripts/codex_run_graph.py` normalizes Codex rollout JSONL and produces terminal, JSON, or Markdown output. Parser regression tests live in `tests/test_codex_run_graph.py`. SwiftUI code is under `macos/AgentRunMap/AgentRunMap/`, organized into `Models/`, `Services/`, and `Views/`; the Xcode project is one level above it. Product notes and the parser/UI contract live in `docs/`. Keep build artifacts outside the repository, preferably in `/tmp/AgentRunMap-DerivedData`.

## Build, Test, and Development Commands

- `./scripts/build_and_run.sh` builds an unsigned Debug app in temporary Derived Data and opens it.
- `open macos/AgentRunMap/AgentRunMap.xcodeproj` starts interactive SwiftUI development in Xcode.
- `python3 -m unittest discover -s tests -v` runs all Python regression tests.
- `python3 -m py_compile scripts/codex_run_graph.py` catches Python syntax errors.
- `plutil -lint macos/AgentRunMap/AgentRunMap/Info.plist` validates the app property list.

Before submitting app changes, run the unsigned `xcodebuild` command documented in `README.md`; CI repeats the Python checks and a Release macOS build.

## Coding Style & Naming Conventions

Use four spaces in Python, type hints, `snake_case` functions, and `PascalCase` classes. Keep the Python runtime free of third-party dependencies, parsing deterministic, malformed input recoverable where safe, and retained text bounded. Follow standard Swift conventions: four-space indentation, `PascalCase` types, `camelCase` members, and `// MARK:` sections for larger files. Keep views focused; place rollout logic in models or services rather than duplicating it in SwiftUI views. No repository-wide formatter is configured, so match surrounding code.

## Testing Guidelines

Tests use Python's `unittest`. Name methods `test_<behavior>` and build rollouts from synthetic JSONL via existing helpers. Every parser fix or new record variant needs a focused regression test. There is currently no Swift test target, so validate UI changes through a clean build and manual launch.

## Commit & Pull Request Guidelines

Use short, imperative, outcome-focused commit subjects, such as `Fix markdown rendering and local file link handling`. Keep commits and PRs narrowly scoped. PR descriptions must explain the user-facing problem, chosen behavior, and validation performed. Link relevant issues, add sanitized before/after screenshots for visual changes, and never include real unreviewed rollout data, credentials, or private paths.

## Security & Privacy

Treat rollout logs and exports as sensitive. Prefer minimal synthetic fixtures, cap copied tool output, and document any feature that sends local data over the network. See `SECURITY.md` for vulnerability reporting.
