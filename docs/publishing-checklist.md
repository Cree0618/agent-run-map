# Public publishing checklist

Use this checklist before the repository's first public push or release.

## Required before the first push

- [x] Commit or otherwise preserve the intended source changes.
- [x] Verify `current-agent-run.md` is absent from all currently reachable refs.
- [x] Start public `main` from a clean beta commit. Keep the private development
  archive outside the public repository.
- [x] Re-run a high-confidence secret scan after rewriting history.
- [x] Use the MIT license for the source beta. Confirm that all contributed code
  and assets may be released under it.
- [x] Use the public repository name `agent-run-map`.
- [x] Replace tracked worked examples with synthetic paths, IDs, and prompts.
- [ ] Push to a temporary private repository first and require all CI jobs to
  pass from a clean GitHub checkout.

If a later scan finds a private export in a reachable ref, one common rewrite
workflow, after committing or backing up local work, is:

```bash
git filter-repo --path current-agent-run.md --invert-paths
```

History rewriting changes commit IDs. Review the result locally before adding a
public remote, and coordinate first if any existing collaborators rely on the
old history.

## Source beta gate

- [x] Run `python3 -m unittest discover -s tests -v` and Python compilation.
- [x] Build the unsigned **Release** configuration from a clean clone.
- [ ] Complete `docs/beta-testing.md` on a second macOS account or machine.
- [x] Confirm the README clearly says that this is a source-only beta.
- [ ] Create a prerelease such as `v0.1.0-beta.1`, with known limitations and
  privacy guidance in the release notes.

## Recommended GitHub settings

- [ ] Enable private vulnerability reporting.
- [ ] Enable secret scanning and push protection where available.
- [ ] Require the `Python 3.10`, `Python 3.13`, and `macOS app` CI checks on the
  default branch.
- [ ] Protect the default branch from force pushes and accidental deletion.
- [ ] Add a concise repository description, screenshot, and topics such as
  `macos`, `swiftui`, `codex`, `developer-tools`, and `visualization`.
- [ ] Review the generated community profile and add a code of conduct when the
  project begins accepting broader community participation.

## Downloadable binary readiness (not required for the source beta)

- [ ] Replace the placeholder app icon with licensed production assets.
- [ ] Set a globally unique bundle identifier owned by the publisher.
- [ ] Add signing, hardened runtime, notarization, and provenance for binaries.
- [ ] Publish checksums and release notes.
- [ ] Test a clean-machine install where no developer tools or Homebrew Python
  are already present.
