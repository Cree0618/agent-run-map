# Agent Run Map 0.1.0 beta 1

This is the first source-only public beta of Agent Run Map, a local-first macOS
viewer for Codex rollout logs.

## What to test

- Recent-session discovery from `~/.codex/sessions`
- Metro, outline, and disk-change views
- Failure highlighting and time-scaled layouts
- Live updates for an active session
- Markdown handoffs and station drill-down
- Optional Resume, Fork, and Better titles through a local Codex CLI installation

## Installation

This prerelease does not include an official downloadable `.app`. Clone the
repository on macOS 14 or newer with Xcode 16 and Python 3.10 or newer, then run:

```bash
./scripts/build_and_run.sh
```

See [Beta testing](beta-testing.md) for the ten-minute smoke test and safe issue
reporting guidance.

## Privacy

Rollouts may contain private prompts, source excerpts, commands, local paths,
and credentials printed by tools. Do not attach an unreviewed rollout or
uncropped screenshot to a public issue.

Normal browsing and parsing remain local. Better titles are opt-in per session and
send only sanitized labels, kind/status, counts, and file basenames through the
user's Codex CLI login. Commands, summaries, IDs, full paths, and tool I/O stay
local.

## Known limitations

- Codex rollout files are an evolving implementation detail, not a stable API.
- The app is intentionally unsandboxed so it can read local Codex sessions.
- Displayed content is bounded but not automatically secret-redacted.
- There is no signed/notarized binary, auto-update, crash reporting, or Swift
  unit-test target yet.
- Source builds use the default placeholder app icon.
- Mid-run Fork from here uses the experimental Codex app-server and can fall
  back to a full-session fork plus a clipboard handoff.
