# Beta testing Agent Run Map

Agent Run Map `0.1.0` is currently a **source-only macOS beta**. The goal of the
beta is to validate rollout compatibility, map usefulness, and first-run
reliability before publishing a signed application.

## Before you start

- Use macOS 14 or newer with Xcode 16 or newer.
- Ensure `python3 --version` reports Python 3.10 or newer.
- Expect the app to read local Codex rollouts from `~/.codex/sessions`.
- Treat those rollouts as private: they may contain prompts, source excerpts,
  command output, local paths, or credentials printed by tools.

Build and open the app from the repository root:

```bash
./scripts/build_and_run.sh
```

The script performs an unsigned local build. It does not install the app in
`/Applications` and does not create an official distributable binary.

## Ten-minute smoke test

Use a non-sensitive Codex session where possible.

1. Open the menu-bar item and confirm recent sessions appear.
2. Open one short session and one tool-heavy session.
3. Switch between **Metro**, **Outline**, and **Disk**.
4. Select several stations and confirm the inspector matches the selected work.
5. In Disk, filter paths and inspect at least one add or update patch.
6. Toggle **Failures**, **Time scale**, and **Full turns**.
7. Copy the Markdown handoff and review it before pasting it anywhere.
8. Start or resume a harmless Codex session and confirm live refresh updates.
9. If Codex CLI is installed, test Resume or Fork on a disposable session.
10. Quit and reopen the app, then confirm the menu-bar workflow still works.

Better titles are optional. Each newly opened session requires confirmation and
explains which sanitized metadata is sent through the user's Codex CLI login.

## Reporting feedback

Use the repository's bug or feature-request issue template. Include:

- macOS, Xcode, Python, and Codex CLI versions;
- the Agent Run Map commit or beta tag;
- expected and actual behavior;
- minimal reproduction steps;
- whether the affected session was active, completed, forked, or a subagent.

Do **not** attach an unreviewed rollout. Prefer a synthetic JSONL fragment. Crop
or redact screenshots so they do not reveal prompts, source code, usernames,
absolute paths, session IDs, commands, or credentials.

## Known beta limitations

- Codex's rollout representation is evolving and is not a stable public API.
- Session discovery currently targets `~/.codex/sessions`.
- Displayed tool output is bounded but is not automatically secret-redacted.
- The SwiftUI application does not yet have a dedicated unit-test target.
- Resume and Fork require a separately installed, authenticated Codex CLI.
- Mid-run Fork from here uses the experimental Codex app-server and may fall
  back to a full-session fork plus a clipboard handoff.
- There is no signed binary, notarization, auto-update, or crash-reporting path.
