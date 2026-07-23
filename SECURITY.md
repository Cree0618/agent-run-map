# Security policy

## Supported versions

Agent Run Map is an early prototype. Security fixes are applied to the current
`main` branch; older commits and unofficial binaries are not supported.

## Reporting a vulnerability

Please do not open a public issue containing a vulnerability, credential,
private rollout, or sensitive tool output. Use GitHub's private vulnerability
reporting feature when it is enabled for the repository. Otherwise, contact the
repository owner through a private channel listed on their GitHub profile and
include only the minimum reproduction details needed.

Useful reports identify the affected commit, impact, reproduction steps, and
whether the issue can expose rollout contents, execute an unintended process,
escape the expected file locations, or send data over the network.

## Sensitive-data model

Rollouts and exports may contain secrets even when Agent Run Map is functioning
as designed. Review and redact them before sharing. The optional Better titles action
sends a bounded, sanitized metadata subset to the service configured by Codex
CLI after per-session confirmation; see the root README for the exact fields.
Resume and Fork are separate, explicit user actions that launch Codex with the
selected session. Ordinary browsing, parsing, searching, and export stay local.
