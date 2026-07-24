#!/usr/bin/env python3
"""Codex rollout JSONL → RunGraph → terminal, JSON, or Markdown export.

Implements the early v1 algorithm from docs/codex-run-graph-schema.md.
"""

from __future__ import annotations

import argparse
import ast
import json
import os
import re
import sys
from collections import defaultdict
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from typing import Any, Iterable

VERIFY_RE = re.compile(
    r"pytest|unittest|cargo test|npm test|pnpm test|jest|vitest|"
    r"go test|make test|\btsc\b|eslint|ruff|mypy|cmake --build|"
    r"xcodebuild|swift (?:test|build)|py_compile|plutil(?:\s+-lint)?|"
    r"git diff --check|(?:bash|zsh) -n",
    re.I,
)
EXPLORE_RE = re.compile(
    r"\b(ls|sed|rg|grep|find|cat|head|tail|wc|file|stat|tree|bat|fd|less|more)\b",
    re.I,
)
PATCH_PATH_RE = re.compile(
    r"(?:^|\\n|\r?\n)[ \t]*\*\*\*\s*(?:Update|Add|Delete) File:\s*"
    r"([^\r\n]*?)(?=\\n|\r?\n|$)",
    re.I,
)
# Captures op + path; used by parse_apply_patch for structured disk filmstrip data.
PATCH_FILE_HEADER_RE = re.compile(
    r"(?:^|\n)[ \t]*\*\*\*\s*(Update|Add|Delete) File:\s*([^\n]+)",
    re.I,
)
PATCH_END_RE = re.compile(r"(?:^|\n)[ \t]*\*\*\*\s*End Patch\b", re.I)

# Rollouts are local but still untrusted input. These bounds prevent a corrupt
# or adversarial JSONL from consuming unbounded memory in the CLI or app.
MAX_ROLLOUT_BYTES = 256 * 1024 * 1024
MAX_JSONL_LINE_CHARS = 8 * 1024 * 1024
MAX_ROLLOUT_RECORDS = 500_000


class RolloutLimitError(ValueError):
    """Raised when a rollout exceeds a deliberate parser safety bound."""


def one_line(text: str | None, limit: int = 80) -> str:
    if not text:
        return ""
    s = " ".join(str(text).split())
    return s if len(s) <= limit else s[: limit - 1] + "…"


def parse_args_blob(raw: Any) -> Any:
    if isinstance(raw, str):
        try:
            return json.loads(raw)
        except json.JSONDecodeError:
            return raw
    return raw


def _normalize_patch_text(raw: Any) -> str:
    """Flatten tool args / escaped dumps into a single patch document string."""
    args = parse_args_blob(raw)
    if isinstance(args, dict):
        for key in ("input", "patch", "content", "text", "body"):
            val = args.get(key)
            if isinstance(val, str) and val.strip():
                args = val
                break
        else:
            args = json.dumps(args)
    text = args if isinstance(args, str) else json.dumps(args)

    # Codex sometimes stores the whole patch in a JS string. Decode exactly one
    # wrapper layer only when file headers are not already separated by real
    # newlines. A one-layer decoder preserves source literals such as `"\\n"`,
    # which are represented as `"\\\\n"` inside the wrapper.
    header_matches = list(PATCH_FILE_HEADER_RE.finditer(text))
    needs_wrapper_decode = not header_matches or any(
        "\\n" in (match.group(2) or "") for match in header_matches
    )
    if "\\n" in text and needs_wrapper_decode:
        text = _decode_escape_layer(text)

    # Prefer the *** Begin Patch … *** End Patch slice when present (drops
    # surrounding `const patch = "…"` glue).
    begin = re.search(r"\*\*\*\s*Begin Patch\b", text, re.I)
    end = PATCH_END_RE.search(text)
    if begin and end and end.start() > begin.start():
        text = text[begin.start() : end.end()]
    elif begin:
        text = text[begin.start() :]

    return text


def _decode_escape_layer(text: str) -> str:
    """Decode one JS/JSON-like string escape layer without touching inner escapes."""
    decoded: list[str] = []
    i = 0
    escapes = {"n": "\n", "t": "\t", "r": "\r", '"': '"', "'": "'", "\\": "\\"}
    while i < len(text):
        char = text[i]
        if char == "\\" and i + 1 < len(text):
            nxt = text[i + 1]
            replacement = escapes.get(nxt)
            if replacement is not None:
                decoded.append(replacement)
                i += 2
                continue
        decoded.append(char)
        i += 1
    return "".join(decoded)


def parse_apply_patch(raw: Any) -> list[dict[str, str]]:
    """Parse apply_patch input into per-file ops.

    Returns a list of dicts::

        {"op": "update"|"add"|"delete", "path": "…", "body": "hunk text…"}

    Paths that appear only inside +/− source lines (not as file headers) are ignored.
    """
    text = _normalize_patch_text(raw)
    if not text.strip():
        return []

    # Cut trailing *** End Patch noise so the last body stays clean.
    end = PATCH_END_RE.search(text)
    if end:
        text = text[: end.start()]

    matches = list(PATCH_FILE_HEADER_RE.finditer(text))
    if not matches:
        # Fallback: path-only regex (legacy headers / odd encodings).
        return [
            {"op": "update", "path": path.strip(), "body": ""}
            for path in PATCH_PATH_RE.findall(text)
            if path.strip()
        ]

    ops: list[dict[str, str]] = []
    seen: set[tuple[str, str]] = set()
    for index, match in enumerate(matches):
        op_raw = (match.group(1) or "Update").strip().lower()
        if op_raw.startswith("add"):
            op = "add"
        elif op_raw.startswith("delete"):
            op = "delete"
        else:
            op = "update"
        path = (match.group(2) or "").strip().strip("`\"'")
        if not path:
            continue
        start = match.end()
        stop = matches[index + 1].start() if index + 1 < len(matches) else len(text)
        body = text[start:stop].strip("\n")
        # Soft-cap body retained for filmstrip previews / re-parse.
        if len(body) > 12_000:
            body = body[:12_000] + "\n…\n"
        key = (op, path)
        if key in seen:
            # Same file touched twice in one patch — keep first body, note later via touches.
            ops.append({"op": op, "path": path, "body": body})
            continue
        seen.add(key)
        ops.append({"op": op, "path": path, "body": body})
    return ops


def tool_family(name: str | None) -> str:
    if not name:
        return "other"
    n = name.lower()
    if n in ("shell_command", "exec_command", "exec", "shell"):
        return "command"
    if n in ("apply_patch",):
        return "patch"
    if n in ("update_plan",):
        return "plan"
    if n in ("spawn_agent",):
        return "spawn_agent"
    if n in ("request_user_input",):
        return "user_input"
    if n in ("write_stdin", "wait", "send_message"):
        return n
    return "other"


def unwrap_js_tool_call(text: str) -> tuple[str | None, str | None]:
    """Newer Codex sometimes logs `const r = await tools.exec_command({cmd:"..."})`.

    Returns (inner_tool_name, primary_arg_string).
    """
    m = re.search(
        r"tools\.(\w+)\(\{([^}]*(?:\{[^}]*\}[^}]*)*)\}\)",
        text,
        re.S,
    )
    if not m:
        # simpler: tools.exec_command({cmd:"..."})
        m = re.search(r"tools\.(\w+)\(", text)
        if not m:
            return None, None
        name = m.group(1)
    else:
        name = m.group(1)
    # pull cmd/command/path string
    for key in ("cmd", "command", "path", "task_name", "plan"):
        km = re.search(
            rf'(?:["\']{key}["\']|{key})\s*:\s*("(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'|`(?:\\.|[^`\\])*`)',
            text,
        )
        if km:
            return name, _decode_string_literal(km.group(1))
    return name, None


_JS_ESCAPE_RE = re.compile(r"\\(u[0-9a-fA-F]{4}|x[0-9a-fA-F]{2}|[\\/\"'`bfnrt])")


def _decode_string_literal(literal: str) -> str:
    """Decode common JS string escapes without corrupting Unicode text."""
    if len(literal) < 2:
        return literal
    if literal[0] == '"':
        try:
            value = json.loads(literal)
            if isinstance(value, str):
                return value
        except json.JSONDecodeError:
            pass
    elif literal[0] == "'":
        try:
            value = ast.literal_eval(literal)
            if isinstance(value, str):
                return value
        except (SyntaxError, ValueError):
            pass

    escapes = {
        "\\": "\\",
        "/": "/",
        '"': '"',
        "'": "'",
        "`": "`",
        "b": "\b",
        "f": "\f",
        "n": "\n",
        "r": "\r",
        "t": "\t",
    }

    def replace(match: re.Match[str]) -> str:
        token = match.group(1)
        if token.startswith("u"):
            return chr(int(token[1:], 16))
        if token.startswith("x"):
            return chr(int(token[1:], 16))
        return escapes[token]

    return _JS_ESCAPE_RE.sub(replace, literal[1:-1])


def extract_command(args: Any) -> str | None:
    args = parse_args_blob(args)
    if isinstance(args, dict):
        for k in ("command", "cmd", "shell_command"):
            if args.get(k):
                return str(args[k])
        # some exec wrappers nest further
        blob = json.dumps(args)
        inner_name, inner_cmd = unwrap_js_tool_call(blob)
        if inner_cmd:
            return inner_cmd
        if inner_name:
            return f"tools.{inner_name}(...)"
        return one_line(blob, 200)
    if isinstance(args, str):
        inner_name, inner_cmd = unwrap_js_tool_call(args)
        if inner_cmd:
            return inner_cmd
        if "tools.update_plan" in args or "update_plan" in args:
            return "update_plan(...)"
        if inner_name:
            return f"tools.{inner_name}(...)"
        return args
    return None


def extract_patch_files(args: Any) -> list[str]:
    """Unique file paths from an apply_patch payload (header markers only)."""
    ops = parse_apply_patch(args)
    if ops:
        return list(dict.fromkeys(op["path"] for op in ops if op.get("path")))
    # Last-resort legacy path scan when structured parse finds nothing.
    text = _normalize_patch_text(args)
    return [m.strip() for m in PATCH_PATH_RE.findall(text) if m.strip()]


def extract_plan_steps(args: Any) -> list[dict[str, str]]:
    args = parse_args_blob(args)
    if isinstance(args, dict):
        steps = args.get("plan") or []
    elif isinstance(args, str):
        steps = []
        # Wrapped JavaScript may use object-literal keys (`step:`) or quoted
        # JSON keys (`"step":`). Inspect each flat inner object and let
        # _js_property handle both forms.
        for body in re.findall(r"\{([^{}]*)\}", args, re.S):
            step = _js_property(body, "step")
            if not step:
                continue
            steps.append(
                {
                    "id": _js_property(body, "id") or str(len(steps)),
                    "step": step,
                    "status": _js_property(body, "status") or "unknown",
                }
            )
    else:
        return []
    out = []
    for i, s in enumerate(steps):
        if not isinstance(s, dict):
            continue
        out.append(
            {
                "id": str(s.get("id") or i),
                "step": str(s.get("step") or ""),
                "status": str(s.get("status") or "unknown"),
            }
        )
    return out


# Lightweight stopwords for plan-step title similarity (not full NLP).
_PLAN_TITLE_STOPWORDS = frozenset(
    {
        "a",
        "an",
        "the",
        "and",
        "or",
        "of",
        "to",
        "for",
        "in",
        "on",
        "with",
        "up",
        "into",
        "from",
        "by",
        "at",
        "as",
        "is",
        "are",
        "be",
        "all",
        "any",
        "its",
        "their",
        "this",
        "that",
        "over",
        "out",
        "via",
        "per",
    }
)
# Minimum Jaccard overlap (after stopword strip) to treat rewritten plan
# step titles as the same spine station.
_PLAN_TITLE_ALIAS_THRESHOLD = 0.55


def normalize_plan_step_title(title: str | None) -> str:
    """Collapse whitespace and case-fold a plan step title for comparison."""
    return " ".join(str(title or "").split()).casefold()


def _stem_plan_token(token: str) -> str:
    """Very small plural stemmer so build/builds and test/tests still match."""
    if len(token) > 4 and token.endswith("s") and not token.endswith("ss"):
        return token[:-1]
    return token


def plan_step_tokens(title: str | None) -> frozenset[str]:
    """Content tokens from a plan step title for soft alias matching."""
    tokens = re.findall(r"[a-z0-9]+", normalize_plan_step_title(title))
    return frozenset(
        _stem_plan_token(token)
        for token in tokens
        if token not in _PLAN_TITLE_STOPWORDS and len(token) > 1
    )


def plan_step_title_similarity(left: str | None, right: str | None) -> float:
    """Jaccard similarity of content tokens; 1.0 for exact normalized titles."""
    if normalize_plan_step_title(left) == normalize_plan_step_title(right):
        return 1.0
    left_tokens = plan_step_tokens(left)
    right_tokens = plan_step_tokens(right)
    if not left_tokens or not right_tokens:
        return 0.0
    union = len(left_tokens | right_tokens)
    if not union:
        return 0.0
    return len(left_tokens & right_tokens) / union


def titles_are_plan_aliases(
    left: str | None,
    right: str | None,
    *,
    threshold: float = _PLAN_TITLE_ALIAS_THRESHOLD,
) -> bool:
    """True when two plan titles are exact or soft matches across rewrites."""
    if normalize_plan_step_title(left) == normalize_plan_step_title(right):
        return True
    if plan_step_title_similarity(left, right) >= threshold:
        return True
    left_tokens = plan_step_tokens(left)
    right_tokens = plan_step_tokens(right)
    if not left_tokens or not right_tokens:
        return False
    shared = left_tokens & right_tokens
    # Two distinctive tokens shared and covering half of the smaller title.
    return len(shared) >= 2 and len(shared) >= 0.5 * min(len(left_tokens), len(right_tokens))


def build_plan_step_alias_sets(
    spine_titles: list[str],
    plan_events: list[Event],
    *,
    threshold: float = _PLAN_TITLE_ALIAS_THRESHOLD,
) -> list[set[str]]:
    """Map each spine step title to normalized titles that refer to the same work.

    Soft-matches rewritten plan wording so tools under a later title still attach
    to the spine station that announced the work. Each normalized title is owned
    by at most one spine step (highest similarity wins; earlier index on ties).
    """
    alias_sets: list[set[str]] = [
        {normalize_plan_step_title(title)} for title in spine_titles
    ]
    if not spine_titles:
        return alias_sets

    candidates: list[str] = []
    seen_candidates: set[str] = set()
    for event in plan_events:
        for step in event.plan_steps or []:
            raw = str(step.get("step") or "").strip()
            norm = normalize_plan_step_title(raw)
            if not raw or norm in seen_candidates:
                continue
            seen_candidates.add(norm)
            candidates.append(raw)

    for candidate in candidates:
        best_index: int | None = None
        best_score = -1.0
        for index, title in enumerate(spine_titles):
            score = plan_step_title_similarity(title, candidate)
            if score > best_score:
                best_score = score
                best_index = index
        if best_index is None:
            continue
        if best_score < threshold and not titles_are_plan_aliases(
            spine_titles[best_index], candidate, threshold=threshold
        ):
            continue

        norm = normalize_plan_step_title(candidate)
        for index, aliases in enumerate(alias_sets):
            if index == best_index:
                continue
            if norm not in aliases:
                continue
            other_score = plan_step_title_similarity(spine_titles[index], candidate)
            if other_score < best_score or (
                other_score == best_score and index > best_index
            ):
                aliases.discard(norm)
        alias_sets[best_index].add(norm)

    return alias_sets


def plan_step_status_in_event(event: Event, alias_norms: set[str]) -> str | None:
    """Return the status of the first plan step whose title is in alias_norms."""
    for candidate in event.plan_steps or []:
        title = normalize_plan_step_title(candidate.get("step") or "")
        if title in alias_norms:
            return str(candidate.get("status") or "unknown")
    return None


def plan_event_has_other_active_step(event: Event, alias_norms: set[str]) -> bool:
    """True when some in_progress step is outside this spine station's aliases."""
    for candidate in event.plan_steps or []:
        if (candidate.get("status") or "") != "in_progress":
            continue
        title = normalize_plan_step_title(candidate.get("step") or "")
        if title not in alias_norms:
            return True
    return False


def split_plan_periods(events: list[Event]) -> list[list[Event]]:
    """Group snapshots of one plan while keeping later plans separate.

    Codex can publish several plans in one long session. A snapshot continues
    the current period when at least half of the smaller plan still aliases its
    steps. A one-step plan in a later user turn starts a new period because a
    generic title such as "Test" is not enough evidence that it is the same job.
    """
    turn_index_by_event: dict[int, int] = {}
    for turn_index, (start, end, _) in enumerate(segment_turns(events)):
        for position in range(start, end):
            turn_index_by_event[id(events[position])] = turn_index

    periods: list[list[Event]] = []
    period_titles: list[str] = []
    period_turn_index: int | None = None
    for event in events:
        if event.kind != "plan_update" or not event.plan_steps:
            continue
        titles = [
            str(step.get("step") or "").strip()
            for step in event.plan_steps
            if str(step.get("step") or "").strip()
        ]
        turn_index = turn_index_by_event.get(id(event))
        if not periods:
            periods.append([event])
            period_titles = titles
            period_turn_index = turn_index
            continue

        matched = sum(
            1
            for title in titles
            if any(titles_are_plan_aliases(title, prior) for prior in period_titles)
        )
        smaller_count = min(len(titles), len(period_titles))
        required = max(1, (smaller_count + 1) // 2)
        crossed_turn = turn_index != period_turn_index
        starts_new_period = matched < required or (
            crossed_turn and smaller_count == 1
        )
        if starts_new_period:
            periods.append([event])
            period_titles = titles
        else:
            periods[-1].append(event)
            for title in titles:
                if not any(titles_are_plan_aliases(title, prior) for prior in period_titles):
                    period_titles.append(title)
        period_turn_index = turn_index
    return periods


def _js_property(text: str, key: str) -> str | None:
    match = re.search(
        rf'(?:["\']{re.escape(key)}["\']|{re.escape(key)})\s*:\s*'
        r'("(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'|`(?:\\.|[^`\\])*`)',
        text,
        re.S,
    )
    return _decode_string_literal(match.group(1)) if match else None


def extract_wrapped_tool_calls(text: str) -> list[tuple[str, str]]:
    """Return every ``tools.name(...)`` call in a free-form JS wrapper."""
    calls: list[tuple[str, str]] = []
    for match in re.finditer(r"tools\.(\w+)\s*\(", text):
        if _inside_js_string(text, match.start()):
            continue
        depth = 1
        i = match.end()
        start = i
        quote: str | None = None
        escaped = False
        while i < len(text) and depth:
            ch = text[i]
            if quote:
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == quote:
                    quote = None
            elif ch in ("\"", "'", "`"):
                quote = ch
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            i += 1
        if depth == 0:
            calls.append((match.group(1), text[start : i - 1].strip()))
    return calls


def _inside_js_string(text: str, position: int) -> bool:
    quote: str | None = None
    escaped = False
    for ch in text[:position]:
        if quote:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == quote:
                quote = None
        elif ch in ("\"", "'", "`"):
            quote = ch
    return quote is not None


_EXIT_PATTERNS = [
    re.compile(r'exit_code["\s:=]+(-?\d+)', re.I),
    re.compile(r"Exit code[:\s]+(-?\d+)", re.I),
    re.compile(r"exited with (?:code|status)\s*(-?\d+)", re.I),
    re.compile(r"Process exited with code (-?\d+)", re.I),
    re.compile(r"Command failed[^\n]{0,80}?(?:code|status)[:\s]+(-?\d+)", re.I),
    re.compile(r"\[exit[_\s-]?code[=:\s]+(-?\d+)\]", re.I),
    re.compile(r'"code"\s*:\s*(-?\d+)'),
]


def _int_or_none(value: Any) -> int | None:
    if value is None or isinstance(value, bool):
        return None
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def _scan_exit_patterns(text: str) -> int | None:
    head = text[:4000]
    for pat in _EXIT_PATTERNS:
        m = pat.search(head)
        if m:
            return int(m.group(1))
    return None


def exit_code_from_output(out: Any, *, _depth: int = 0) -> int | None:
    """Best-effort exit code from Codex tool outputs (dict or string)."""
    if out is None or _depth > 4:
        return None

    if isinstance(out, dict):
        for key in ("exit_code", "exitCode", "status_code"):
            code = _int_or_none(out.get(key))
            if code is not None:
                return code
        code = _int_or_none(out.get("code"))
        if code is not None and -1 <= code <= 128:
            return code
        for k in ("metadata", "result", "output", "process", "exec"):
            nested = out.get(k)
            if nested is None or nested is out:
                continue
            code = exit_code_from_output(nested, _depth=_depth + 1)
            if code is not None:
                return code
        if out.get("success") is True:
            return 0
        if out.get("success") is False:
            return 1
        # pattern-scan serialized form only (do not re-parse as JSON)
        try:
            blob = json.dumps(out)[:4000]
        except (TypeError, ValueError):
            blob = str(out)[:4000]
        return _scan_exit_patterns(blob)

    if isinstance(out, (int, float)) and not isinstance(out, bool):
        return int(out)

    if isinstance(out, list):
        for item in out[:20]:
            code = exit_code_from_output(item, _depth=_depth + 1)
            if code is not None:
                return code
        return None

    if not isinstance(out, str):
        return None

    text = out.strip()
    if not text:
        return None
    if text in ("ok", "OK", "success", "Success", "completed"):
        return 0

    # JSON string payload — parse once, then only pattern-scan if needed
    if text[0] in "{[":
        try:
            parsed = json.loads(text)
        except json.JSONDecodeError:
            parsed = None
        if isinstance(parsed, (dict, list, int, float, str)):
            code = exit_code_from_output(parsed, _depth=_depth + 1)
            if code is not None:
                return code

    return _scan_exit_patterns(text)


def result_status(payload: dict[str, Any], out: Any) -> tuple[str, int | None]:
    """Return (status, exit_code) for a tool result payload."""
    # Desktop exec wrappers put the authoritative result in the first content
    # part, followed by arbitrary command output that may itself mention an
    # exit_code. Honor the envelope before scanning stdout text.
    envelope_head = _flatten_tool_payload(out)[:240].lower()
    if envelope_head.startswith("script failed"):
        return "failed", None
    if envelope_head.startswith("script completed"):
        return "ok", 0
    code = exit_code_from_output(out)
    raw_status = payload.get("status")
    if isinstance(raw_status, str):
        rs = raw_status.lower()
        if rs in ("failed", "error", "errored", "cancelled", "canceled", "aborted"):
            return "failed", code if code is not None else 1
        if rs in ("completed", "success", "ok", "done") and code is None:
            return "ok", 0
    if code is not None:
        return ("ok" if code == 0 else "failed"), code
    try:
        cue_text = out if isinstance(out, str) else json.dumps(out)
    except (TypeError, ValueError):
        cue_text = str(out)
    cue_low = cue_text[:4000].lower()
    # Current Codex desktop custom-tool envelopes report completion in nested
    # content blocks rather than an exit_code field.
    if "script failed" in cue_low:
        return "failed", None
    if "script completed" in cue_low:
        return "ok", 0
    # textual failure cues when no code
    if isinstance(out, str):
        low = out[:2000].lower()
        if "traceback (most recent call last)" in low:
            return "failed", None
        if re.search(r"\b(command not found|permission denied|no such file)\b", low):
            return "failed", None
    return "unknown", None


def _flatten_tool_payload(val: Any, *, depth: int = 0) -> str:
    """Turn Codex tool I/O blobs into readable plain text.

    Codex often stores outputs as::

        [{"type": "input_text", "text": "line1\\nline2"}, ...]

    or as a JSON string wrapping that array. We unwrap those so the macOS
    inspector shows real newlines instead of raw JSON.
    """
    if val is None:
        return ""
    if depth > 6:
        return str(val)

    # String may itself be JSON
    if isinstance(val, str):
        s = val.strip()
        if not s:
            return ""
        if (s.startswith("[") or s.startswith("{")) and len(s) > 1:
            try:
                return _flatten_tool_payload(json.loads(s), depth=depth + 1)
            except json.JSONDecodeError:
                pass
        # Literal "\\n" sequences from double-encoded dumps
        if "\\n" in s and "\n" not in s:
            s = s.replace("\\n", "\n").replace("\\t", "\t")
        return s

    if isinstance(val, list):
        # Content-part array: extract text / note images
        parts: list[str] = []
        all_parts = True
        for item in val:
            if isinstance(item, dict) and "type" in item:
                t = str(item.get("type") or "")
                if t in ("input_text", "output_text", "text"):
                    parts.append(_flatten_tool_payload(item.get("text"), depth=depth + 1))
                elif t in ("input_image", "image", "image_url"):
                    parts.append("[image]")
                elif "text" in item:
                    parts.append(_flatten_tool_payload(item.get("text"), depth=depth + 1))
                else:
                    all_parts = False
                    break
            else:
                all_parts = False
                break
        if all_parts and parts:
            return "".join(parts)
        # Generic list — join readable pieces
        chunks = [_flatten_tool_payload(x, depth=depth + 1) for x in val]
        chunks = [c for c in chunks if c]
        return "\n".join(chunks)

    if isinstance(val, dict):
        # Prefer known text fields
        for key in ("text", "output", "content", "message", "stdout", "stderr", "result"):
            if key in val and val[key] is not None:
                inner = _flatten_tool_payload(val[key], depth=depth + 1)
                if inner:
                    return inner
        # Small dict → pretty JSON; large → key: value lines
        try:
            return json.dumps(val, ensure_ascii=False, indent=2)
        except (TypeError, ValueError):
            return str(val)

    return str(val)


def _cap_text(val: Any, limit: int = 8_000) -> str | None:
    if val is None:
        return None
    s = _flatten_tool_payload(val).strip()
    if not s:
        return None
    # Drop empty JSON shells
    if s in ("{}", "[]", "null"):
        return None
    return s if len(s) <= limit else s[: limit - 1] + "…"


def continuation_reference(name: str | None, args: Any) -> tuple[str, str] | None:
    """Return the process handle consumed by a wait/write continuation call."""
    family = tool_family(name)
    if family not in ("wait", "write_stdin"):
        return None
    parsed = parse_args_blob(args)
    if not isinstance(parsed, dict):
        return None
    if family == "wait" and parsed.get("cell_id") is not None:
        return ("cell", str(parsed["cell_id"]))
    if parsed.get("session_id") is not None:
        return ("session", str(parsed["session_id"]))
    return None


def continuation_handles(output: str | None) -> list[tuple[str, str]]:
    """Find process handles emitted when a command yields before completion."""
    if not output:
        return []
    handles: list[tuple[str, str]] = []
    for match in re.finditer(r"\bcell ID ([A-Za-z0-9._:-]+)", output, re.I):
        handles.append(("cell", match.group(1)))
    for match in re.finditer(r"session:(\d+)\b", output, re.I):
        handles.append(("session", match.group(1)))
    return list(dict.fromkeys(handles))


@dataclass
class Event:
    id: str
    seq: int
    ts: str
    kind: str
    title: str
    status: str = "unknown"
    turn_id: str | None = None
    call_id: str | None = None
    tool_family: str | None = None
    tool_raw: str | None = None
    command: str | None = None
    files: list[str] = field(default_factory=list)
    exit_code: int | None = None
    plan_steps: list[dict[str, str]] | None = None
    child_session_id: str | None = None
    agent_path: str | None = None
    text: str | None = None
    # Capped tool I/O for the inspector (full blobs stay on disk).
    input_text: str | None = None
    output_text: str | None = None


@dataclass
class SessionRef:
    session_id: str
    rollout_path: str
    cwd: str | None = None
    branch: str | None = None
    title: str | None = None
    thread_source: str = "unknown"
    parent_session_id: str | None = None
    agent_nickname: str | None = None
    agent_path: str | None = None
    started_at: str | None = None
    updated_at: str | None = None
    originator: str | None = None
    # True while the latest Codex task has started but has not completed/aborted.
    in_progress: bool = False


@dataclass
class GraphNode:
    id: str
    kind: str
    title: str
    status: str
    ts_start: str
    ts_end: str | None
    tool_calls: int = 0
    files: list[str] = field(default_factory=list)
    sample_commands: list[str] = field(default_factory=list)
    summary_text: str | None = None
    child_session_id: str | None = None
    children: list[str] = field(default_factory=list)
    depth_hint: int = 0
    # Per-tool I/O crumbs for the detail inspector (capped strings).
    tool_io: list[dict[str, Any]] = field(default_factory=list)
    # Codex turn UUID when known (task_started / turn_context) — for mid-run fork.
    turn_id: str | None = None


def first_turn_id(events: list[Event], start: int = 0, end: int | None = None) -> str | None:
    """Return the first non-empty Codex turn_id in an event slice."""
    stop = len(events) if end is None else end
    for event in events[start:stop]:
        if event.turn_id:
            return event.turn_id
    return None


def enclosing_turn_id(events: list[Event], start: int, end: int) -> str | None:
    """Best-effort turn id for a work interval.

    Current Codex rollouts emit ``task_started`` before the user message and
    therefore before plan updates. Prefer an id inside the interval, then use
    the closest preceding task boundary when the interval begins mid-turn.
    """
    found = first_turn_id(events, start, end)
    if found:
        return found
    for event in reversed(events[:start]):
        if event.kind in ("task_start", "task_end") and event.turn_id:
            return event.turn_id
    return None


def normalize_tool_call_events(
    name: str | None,
    args: Any,
    *,
    call_id: str | None,
    seq: int,
    ts: str,
) -> list[Event]:
    """Normalize a native call or all inner calls in a JS exec wrapper."""
    specs: list[tuple[str | None, Any]] = [(name, args)]
    if tool_family(name) == "command" and isinstance(args, str):
        wrapped = extract_wrapped_tool_calls(args)
        if wrapped:
            specs = wrapped

    normalized: list[Event] = []
    for offset, (raw_name, raw_args) in enumerate(specs):
        event_seq = seq + offset
        fam = tool_family(raw_name)
        arg_s = raw_args if isinstance(raw_args, str) else json.dumps(raw_args) if raw_args is not None else ""

        if fam == "plan":
            steps = extract_plan_steps(raw_args)
            parsed = parse_args_blob(raw_args)
            explanation = str(parsed.get("explanation") or "") if isinstance(parsed, dict) else ""
            normalized.append(
                Event(
                    id=f"e{event_seq}", seq=event_seq, ts=ts,
                    kind="plan_update",
                    title=one_line(explanation or f"plan ({len(steps)} steps)", 100),
                    call_id=call_id, tool_family=fam, tool_raw=raw_name,
                    plan_steps=steps, status="ok",
                )
            )
            continue

        if fam == "spawn_agent":
            parsed = parse_args_blob(raw_args)
            task_name = ""
            if isinstance(parsed, dict):
                task_name = str(parsed.get("task_name") or parsed.get("name") or "")
            task_name = task_name or _js_property(arg_s, "task_name") or ""
            normalized.append(
                Event(
                    id=f"e{event_seq}", seq=event_seq, ts=ts,
                    kind="tool_call", title=one_line(f"spawn_agent {task_name}", 100),
                    call_id=call_id, tool_family=fam, tool_raw=raw_name,
                    agent_path=task_name or None, status="active",
                )
            )
            continue

        if fam == "patch":
            # A wrapper may pass a variable to apply_patch; the patch text then
            # lives in the surrounding JS. Fall back to the original payload.
            patch_source = raw_args
            files = extract_patch_files(patch_source)
            if not files and raw_args is not args:
                patch_source = args
                files = extract_patch_files(args)
            normalized.append(
                Event(
                    id=f"e{event_seq}", seq=event_seq, ts=ts,
                    kind="tool_call",
                    title=one_line("patch " + (", ".join(files[:3]) if files else "(files?)"), 100),
                    call_id=call_id, tool_family=fam, tool_raw=raw_name,
                    files=files, status="unknown", input_text=_cap_text(patch_source, 6_000),
                )
            )
            continue

        if fam == "command":
            command = (
                (arg_s and (_js_property(arg_s, "cmd") or _js_property(arg_s, "command")))
                or extract_command(raw_args)
                or ""
            )
            normalized.append(
                Event(
                    id=f"e{event_seq}", seq=event_seq, ts=ts,
                    kind="tool_call", title=one_line(command, 100),
                    call_id=call_id, tool_family=fam, tool_raw=raw_name,
                    command=command, status="unknown",
                    input_text=_cap_text(command or raw_args, 4_000),
                )
            )
            continue

        normalized.append(
            Event(
                id=f"e{event_seq}", seq=event_seq, ts=ts,
                kind="tool_call", title=one_line(f"{raw_name}", 100),
                call_id=call_id, tool_family=fam, tool_raw=raw_name,
                status="unknown", input_text=_cap_text(raw_args, 4_000),
            )
        )
    return normalized


def parse_rollout(path: Path) -> tuple[SessionRef, list[Event]]:
    try:
        size = path.stat().st_size
    except OSError as error:
        raise RolloutLimitError(f"Could not inspect rollout: {error}") from error
    if size > MAX_ROLLOUT_BYTES:
        raise RolloutLimitError(
            f"Rollout is {size // (1024 * 1024)} MB; the safety limit is "
            f"{MAX_ROLLOUT_BYTES // (1024 * 1024)} MB"
        )

    events: list[Event] = []
    session = SessionRef(session_id=path.stem, rollout_path=str(path))
    seq = 0
    pending_calls: dict[str, list[int]] = {}  # call_id -> normalized event indices
    continuation_targets: dict[tuple[str, str], list[int]] = {}
    continuation_calls: dict[str, tuple[str, str]] = {}
    saw_session_meta = False

    # filename uuid fallback
    m = re.search(
        r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})",
        path.name,
        re.I,
    )
    if m:
        session.session_id = m.group(1)

    with path.open(encoding="utf-8", errors="replace") as f:
        for record_number, line in enumerate(f, start=1):
            if record_number > MAX_ROLLOUT_RECORDS:
                raise RolloutLimitError(
                    f"Rollout exceeds the {MAX_ROLLOUT_RECORDS:,}-record safety limit"
                )
            if len(line) > MAX_JSONL_LINE_CHARS:
                raise RolloutLimitError(
                    f"JSONL record {record_number:,} exceeds the "
                    f"{MAX_JSONL_LINE_CHARS // (1024 * 1024)} MB line limit"
                )
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(rec, dict):
                continue
            ts = rec.get("timestamp") or ""
            rtype = rec.get("type") or ""
            payload = rec.get("payload") or {}
            if not isinstance(payload, dict):
                payload = {}

            if not session.started_at and ts:
                session.started_at = ts
            if ts:
                session.updated_at = ts

            if rtype == "session_meta":
                # Subagent rollouts can replay the parent's session_meta later in
                # the file. The first record is the canonical identity for this
                # rollout; accepting a later replay collapses child and parent IDs.
                if saw_session_meta:
                    continue
                saw_session_meta = True
                session.session_id = (
                    payload.get("id")
                    or payload.get("session_id")
                    or session.session_id
                )
                session.cwd = payload.get("cwd") or session.cwd
                git = payload.get("git") or {}
                if isinstance(git, dict):
                    session.branch = git.get("branch") or session.branch
                session.originator = payload.get("originator") or session.originator
                ts_src = payload.get("thread_source")
                if ts_src:
                    session.thread_source = str(ts_src)
                else:
                    src = payload.get("source")
                    if isinstance(src, dict) and "subagent" in src:
                        session.thread_source = "subagent"
                    elif session.thread_source == "unknown":
                        session.thread_source = "user"
                session.parent_session_id = (
                    payload.get("forked_from_id")
                    or payload.get("parent_thread_id")
                    or session.parent_session_id
                )
                session.agent_nickname = payload.get("agent_nickname")
                session.agent_path = payload.get("agent_path")
                events.append(
                    Event(
                        id=f"e{seq}",
                        seq=seq,
                        ts=ts,
                        kind="session_meta",
                        title=one_line(
                            f"{session.cwd or '?'} @ {session.branch or '—'}"
                        ),
                    )
                )
                seq += 1
                continue

            if rtype == "event_msg":
                et = payload.get("type") or ""
                if et == "token_count":
                    continue
                if et == "user_message":
                    text = payload.get("message") or ""
                    # Short title for session list / terminal; full body kept in text.
                    title = one_line(text, 100)
                    if not session.title and title:
                        session.title = title
                    events.append(
                        Event(
                            id=f"e{seq}",
                            seq=seq,
                            ts=ts,
                            kind="user_message",
                            title=title or "(empty user message)",
                            # Keep enough for the detail inspector (UI soft-caps long dumps).
                            text=text[:12_000] if isinstance(text, str) else None,
                            status="ok",
                        )
                    )
                    seq += 1
                elif et == "agent_message":
                    text = payload.get("message") or payload.get("text") or ""
                    events.append(
                        Event(
                            id=f"e{seq}",
                            seq=seq,
                            ts=ts,
                            kind="agent_message",
                            title=one_line(text, 100),
                            text=text[:8_000] if isinstance(text, str) else None,
                            status="ok",
                        )
                    )
                    seq += 1
                elif et == "agent_reasoning":
                    text = payload.get("text") or ""
                    # prefer **heading**
                    hm = re.search(r"\*\*([^*]+)\*\*", text)
                    title = one_line(hm.group(1) if hm else text, 80)
                    events.append(
                        Event(
                            id=f"e{seq}",
                            seq=seq,
                            ts=ts,
                            kind="reasoning",
                            title=title or "reasoning",
                            status="ok",
                        )
                    )
                    seq += 1
                elif et == "task_started":
                    events.append(
                        Event(
                            id=f"e{seq}",
                            seq=seq,
                            ts=ts,
                            kind="task_start",
                            title="task started",
                            turn_id=payload.get("turn_id"),
                            status="active",
                        )
                    )
                    seq += 1
                elif et == "task_complete":
                    last = payload.get("last_agent_message") or ""
                    dur = payload.get("duration_ms")
                    title = one_line(last, 100) if last else "task complete"
                    if dur is not None:
                        try:
                            title = f"{title} ({float(dur)/1000:.0f}s)"
                        except (TypeError, ValueError):
                            pass
                    events.append(
                        Event(
                            id=f"e{seq}",
                            seq=seq,
                            ts=ts,
                            kind="task_end",
                            title=title,
                            turn_id=payload.get("turn_id"),
                            text=last[:2000] if isinstance(last, str) else None,
                            status="done" if last is not None else "unknown",
                        )
                    )
                    seq += 1
                elif et == "turn_aborted":
                    events.append(
                        Event(
                            id=f"e{seq}",
                            seq=seq,
                            ts=ts,
                            kind="turn_abort",
                            title="turn aborted",
                            status="aborted",
                        )
                    )
                    seq += 1
                elif et == "context_compacted":
                    events.append(
                        Event(
                            id=f"e{seq}",
                            seq=seq,
                            ts=ts,
                            kind="compact",
                            title="context compacted",
                            status="ok",
                        )
                    )
                    seq += 1
                elif et == "sub_agent_activity":
                    kind = payload.get("kind") or "activity"
                    ap = payload.get("agent_path")
                    cid = payload.get("agent_thread_id")
                    title = one_line(
                        f"subagent {kind}: {ap or cid or '?'}", 100
                    )
                    if kind == "started":
                        event_kind, event_status = "subagent_start", "active"
                    elif kind in ("completed", "finished", "done"):
                        event_kind, event_status = "subagent_progress", "done"
                    elif kind in ("interrupted", "cancelled", "canceled", "aborted", "failed"):
                        event_kind, event_status = "subagent_progress", "aborted"
                    else:
                        event_kind, event_status = "subagent_progress", "unknown"
                    events.append(
                        Event(
                            id=f"e{seq}",
                            seq=seq,
                            ts=ts,
                            kind=event_kind,
                            title=title,
                            child_session_id=cid,
                            agent_path=ap,
                            status=event_status,
                        )
                    )
                    seq += 1
                continue

            if rtype == "compacted":
                events.append(
                    Event(
                        id=f"e{seq}",
                        seq=seq,
                        ts=ts,
                        kind="compact",
                        title="context compacted",
                        status="ok",
                    )
                )
                seq += 1
                continue

            if rtype == "response_item":
                rt = payload.get("type") or ""
                name = payload.get("name")
                call_id = payload.get("call_id")

                if rt in ("function_call", "custom_tool_call"):
                    args = payload.get("arguments")
                    if args is None:
                        args = payload.get("input")
                    if call_id:
                        reference = continuation_reference(name, args)
                        if reference:
                            continuation_calls[call_id] = reference
                    normalized = normalize_tool_call_events(
                        name, args, call_id=call_id, seq=seq, ts=ts
                    )
                    events.extend(normalized)
                    if call_id and normalized:
                        pending_calls[call_id] = list(
                            range(len(events) - len(normalized), len(events))
                        )
                    seq += len(normalized)

                elif rt in ("function_call_output", "custom_tool_call_output"):
                    out = payload.get("output")
                    status, code = result_status(payload, out)
                    title = (
                        f"result exit={code}"
                        if code is not None
                        else f"result ({status})"
                    )
                    out_text = _cap_text(out, 6_000)
                    events.append(
                        Event(
                            id=f"e{seq}",
                            seq=seq,
                            ts=ts,
                            kind="tool_result",
                            title=title,
                            call_id=call_id,
                            exit_code=code,
                            status=status,
                            output_text=out_text,
                        )
                    )
                    matched_pending = (
                        pending_calls.pop(call_id)
                        if call_id and call_id in pending_calls
                        else []
                    )
                    for pending_index in matched_pending:
                        pending = events[pending_index]
                        if pending.tool_family == "spawn_agent" and status == "ok":
                            pending.status = "active"
                        else:
                            pending.status = status
                        pending.exit_code = code
                        pending.output_text = out_text

                    # A handle can sit after a long progress log that is clipped
                    # from the text shown in the app. Scan the full result value.
                    next_handles = continuation_handles(_flatten_tool_payload(out))
                    continuation = (
                        continuation_calls.pop(call_id, None) if call_id else None
                    )
                    continued_indexes = (
                        continuation_targets.get(continuation, [])
                        if continuation
                        else []
                    )
                    if continued_indexes:
                        for pending_index in continued_indexes:
                            pending = events[pending_index]
                            pending.output_text = out_text
                            if next_handles:
                                pending.status = "unknown"
                                pending.exit_code = None
                            else:
                                pending.status = status
                                pending.exit_code = code
                        for handle in next_handles:
                            continuation_targets[handle] = continued_indexes
                    elif continuation is None and matched_pending and next_handles:
                        for pending_index in matched_pending:
                            events[pending_index].status = "unknown"
                            events[pending_index].exit_code = None
                        for handle in next_handles:
                            continuation_targets[handle] = matched_pending
                    seq += 1
                continue

            # turn_context, world_state, etc. ignored

    # Codex emits task boundaries in order. Keeping this on the session payload
    # lets clients distinguish a genuinely running turn from a merely recent file.
    for event in events:
        if event.kind == "task_start":
            session.in_progress = True
        elif event.kind in ("task_end", "turn_abort"):
            session.in_progress = False
    return session, events


def segment_turns(events: list[Event]) -> list[tuple[int, int, Event | None]]:
    """Return list of (start_idx, end_idx_exclusive, user_event_or_None)."""
    user_idxs = [i for i, e in enumerate(events) if e.kind == "user_message"]
    if not user_idxs:
        return [(0, len(events), None)] if events else []

    # Modern rollouts emit task_started before user_message. Include that
    # boundary in the user's window so its turn_id is not stranded in a
    # preamble. Older user-first rollouts continue to start at the message.
    starts: list[int] = []
    previous_user = -1
    for user_idx in user_idxs:
        preceding_starts = [
            index
            for index in range(previous_user + 1, user_idx + 1)
            if events[index].kind == "task_start"
        ]
        starts.append(preceding_starts[-1] if preceding_starts else user_idx)
        previous_user = user_idx

    turns = [
        (
            start,
            starts[index + 1] if index + 1 < len(starts) else len(events),
            events[user_idxs[index]],
        )
        for index, start in enumerate(starts)
    ]
    # Preserve a genuine preamble, but exclude session metadata before the
    # first task boundary from the actionable turn.
    if starts[0] > 0:
        turns.insert(0, (0, starts[0], None))
    return turns


def classify_command(cmd: str) -> str:
    if "update_plan" in cmd:
        return "command"  # plan handled separately when native; else keep visible
    if VERIFY_RE.search(cmd):
        return "verify"
    if EXPLORE_RE.search(cmd):
        return "explore"
    # reading via python/sed often
    if re.search(r"sed -n|python3? -c|wc -l|head ", cmd):
        return "explore"
    # remote shell still often explore/verify by payload
    if cmd.strip().startswith("ssh ") and VERIFY_RE.search(cmd):
        return "verify"
    return "command"


def _group_status(group: list[Event]) -> str:
    if any(e.status == "failed" for e in group):
        return "failed"
    if any(e.status in ("aborted", "abandoned") for e in group):
        return "aborted"
    if any(e.status == "ok" for e in group):
        return "done"
    if any(e.status == "active" for e in group) and not any(
        e.status in ("done", "ok") for e in group
    ):
        return "active"
    if all(e.status in ("done", "ok") for e in group):
        return "done"
    return "unknown"


def _retitle_node(node: GraphNode) -> None:
    if node.kind == "explore":
        node.title = f"Explored ({node.tool_calls} reads/searches)"
    elif node.kind == "edit":
        n = len(node.files)
        title = f"Edited {n} file{'s' if n != 1 else ''}"
        if node.files:
            title += ": " + ", ".join(Path(f).name for f in node.files[:3])
            if n > 3:
                title += f" +{n - 3}"
        node.title = title
    elif node.kind == "verify":
        if node.sample_commands:
            base = one_line(node.sample_commands[0], 66)
            if node.tool_calls > 1:
                base += f" (+{node.tool_calls - 1})"
            node.title = base
        else:
            node.title = f"Verify ({node.tool_calls} cmds)"


def merge_adjacent_clusters(nodes: list[GraphNode]) -> list[GraphNode]:
    """Merge consecutive explore/explore or edit/edit children."""
    if not nodes:
        return nodes
    out: list[GraphNode] = []
    for n in nodes:
        if (
            out
            and out[-1].kind == n.kind
            and n.kind in ("explore", "edit")
            and out[-1].status != "failed"
            and n.status != "failed"
        ):
            prev = out[-1]
            prev.tool_calls += n.tool_calls
            prev.files = list(dict.fromkeys(prev.files + n.files))[:20]
            prev.sample_commands = (prev.sample_commands + n.sample_commands)[:3]
            prev.tool_io = (prev.tool_io + n.tool_io)[:24]
            prev.ts_end = n.ts_end or prev.ts_end
            if prev.status == "unknown" and n.status == "done":
                prev.status = "done"
            elif n.status == "done" and prev.status == "done":
                pass
            elif n.status == "unknown" and prev.status == "done":
                pass
            _retitle_node(prev)
        else:
            out.append(n)
    return out


def _subagent_name(node: GraphNode) -> str | None:
    """Stable nickname for a subagent (task name / agent path leaf)."""
    t = node.title or ""
    for pat in (
        r"spawn_agent\s+([\w.-]+)",
        r"/root/([\w.-]+)",
        r"started:\s*.*/([\w.-]+)",
        r"^([\w.-]+)\s*→",
        r"subagent\s+\w+:\s*.*/([\w.-]+)",
    ):
        m = re.search(pat, t, re.I)
        if m:
            return m.group(1).lower()
    if node.child_session_id:
        return None
    cleaned = re.sub(r"^(spawn_agent|subagent)\s*", "", t, flags=re.I).strip()
    cleaned = cleaned.split()[0] if cleaned else ""
    return cleaned.lower() or None


def _format_subagent_title(node: GraphNode) -> str:
    name = _subagent_name(node) or "subagent"
    if node.child_session_id:
        return one_line(f"{name} → {node.child_session_id[:8]}…", 80)
    return one_line(f"spawn_agent {name}", 80)


def dedupe_subagents(nodes: list[GraphNode]) -> list[GraphNode]:
    """Collapse spawn_agent tool + sub_agent_activity for the same child.

    Matching prefers nickname/path (repo_hardware_audit) so a spawn without
    thread id merges into the following activity event that has one.
    """
    out: list[GraphNode] = []
    # name -> index in out for open (not yet finalized) subagent
    by_name: dict[str, int] = {}
    by_id: dict[str, int] = {}

    for n in nodes:
        if n.kind != "subagent":
            out.append(n)
            continue

        name = _subagent_name(n)
        cid = n.child_session_id
        prev_idx: int | None = None
        if cid and cid in by_id:
            prev_idx = by_id[cid]
        elif name and name in by_name:
            candidate = by_name[name]
            previous_id = out[candidate].child_session_id
            if not (cid and previous_id and cid != previous_id):
                prev_idx = candidate

        if prev_idx is not None:
            prev = out[prev_idx]
            if n.child_session_id and not prev.child_session_id:
                prev.child_session_id = n.child_session_id
            if n.tool_calls:
                prev.tool_calls = max(prev.tool_calls, n.tool_calls)
            if n.status in ("failed", "aborted", "abandoned"):
                prev.status = n.status
            elif n.status in ("done", "ok"):
                prev.status = "done"
            elif prev.status == "unknown" and n.status == "active":
                prev.status = "active"
            prev.ts_end = n.ts_end or prev.ts_end
            prev.title = _format_subagent_title(prev)
            if prev.child_session_id:
                by_id[prev.child_session_id] = prev_idx
            if name:
                by_name[name] = prev_idx
            continue

        n.status = "done" if n.status == "ok" else n.status
        n.title = _format_subagent_title(n)
        idx = len(out)
        out.append(n)
        if name:
            by_name[name] = idx
        if n.child_session_id:
            by_id[n.child_session_id] = idx
    return out


def dedupe_graph_subagents(nodes: list[GraphNode]) -> list[GraphNode]:
    """Merge spawn/activity copies that were built in different plan periods."""
    subagents = sorted(
        (node for node in nodes if node.kind == "subagent"),
        key=lambda node: (node.ts_start or "", node.id),
    )
    canonical: list[GraphNode] = []
    replacements: dict[str, str] = {}
    by_name: dict[str, GraphNode] = {}
    by_id: dict[str, GraphNode] = {}

    for node in subagents:
        name = _subagent_name(node)
        child_id = node.child_session_id
        previous = by_id.get(child_id) if child_id else None
        if previous is None and name:
            candidate = by_name.get(name)
            if candidate is not None and not (
                child_id
                and candidate.child_session_id
                and child_id != candidate.child_session_id
            ):
                previous = candidate
        if previous is None:
            canonical.append(node)
            if name:
                by_name[name] = node
            if child_id:
                by_id[child_id] = node
            continue

        replacements[node.id] = previous.id
        if child_id and not previous.child_session_id:
            previous.child_session_id = child_id
            by_id[child_id] = previous
        if node.status in ("failed", "aborted", "abandoned"):
            previous.status = node.status
        elif node.status in ("done", "ok"):
            previous.status = "done"
        previous.ts_end = node.ts_end or previous.ts_end
        previous.title = _format_subagent_title(previous)

    if not replacements:
        return nodes

    canonical_ids = {node.id for node in canonical}
    owner_by_child: dict[str, str] = {}
    for parent in nodes:
        for child_id in parent.children:
            if child_id in canonical_ids:
                owner_by_child.setdefault(child_id, parent.id)

    for parent in nodes:
        rewritten: list[str] = []
        for child_id in parent.children:
            mapped = replacements.get(child_id, child_id)
            owner = owner_by_child.get(mapped)
            if owner is not None and owner != parent.id and child_id in replacements:
                continue
            if mapped not in rewritten:
                rewritten.append(mapped)
        parent.children = rewritten

    duplicate_ids = set(replacements)
    return [node for node in nodes if node.id not in duplicate_ids]


def compress_window(
    events: list[Event],
    start: int,
    end: int,
    parent_id: str,
    id_prefix: str,
    *,
    turn_id: str | None = None,
) -> tuple[list[GraphNode], list[GraphNode]]:
    """Compress tool activity in [start, end) into child nodes.

    Returns ``(top_level, nested)``:
    - *top_level* — direct children of the turn (includes a ``cluster`` node when capped)
    - *nested* — nodes reachable only under a cluster (must still be in the graph payload)
    """
    nodes: list[GraphNode] = []
    i = start
    child_n = 0
    inherited_turn_id = turn_id or first_turn_id(events, start, end)

    def flush_group(kind: str, group: list[Event]) -> None:
        nonlocal child_n
        if not group:
            return
        child_n += 1
        files: list[str] = []
        cmds: list[str] = []
        tool_io: list[dict[str, Any]] = []
        for e in group:
            files.extend(e.files)
            if e.command:
                cmds.append(one_line(e.command, 70))
            if e.kind in ("tool_call", "subagent_start") or e.command or e.input_text:
                tool_io.append(
                    {
                        "seq": e.seq,
                        "call_id": e.call_id,
                        "family": e.tool_family,
                        "command": e.command or e.title,
                        "files": e.files,
                        "input": e.input_text,
                        "output": e.output_text,
                        "status": e.status,
                        "exit_code": e.exit_code,
                    }
                )
        uniq_files = list(dict.fromkeys(files))
        st = _group_status(group)

        if kind == "explore":
            title = f"Explored ({len(group)} reads/searches)"
        elif kind == "edit":
            n = len(uniq_files)
            title = f"Edited {n} file{'s' if n != 1 else ''}"
            if uniq_files:
                title += ": " + ", ".join(Path(f).name for f in uniq_files[:3])
                if n > 3:
                    title += f" +{n - 3}"
        elif kind == "verify":
            if cmds:
                title = one_line(cmds[0], 60)
                if len(group) > 1:
                    title += f" (+{len(group) - 1})"
            else:
                title = f"Verify ×{len(group)}"
        elif kind == "subagent":
            title = group[0].title
        else:
            title = one_line(cmds[0], 70) if cmds else f"{kind} ×{len(group)}"

        child_id = next((e.child_session_id for e in group if e.child_session_id), None)
        agent_path = next((e.agent_path for e in group if e.agent_path), None)
        if kind == "subagent" and agent_path and "spawn_agent" in title:
            title = f"spawn_agent {agent_path}"
        group_turn_id = next((e.turn_id for e in group if e.turn_id), None) or inherited_turn_id

        nodes.append(
            GraphNode(
                id=f"{id_prefix}_{kind}_{child_n}",
                kind=kind if kind != "subagent" else "subagent",
                title=title,
                status=st,
                ts_start=group[0].ts,
                ts_end=group[-1].ts,
                tool_calls=len(group),
                files=uniq_files[:12],
                sample_commands=cmds[:3],
                child_session_id=child_id,
                depth_hint=1,
                tool_io=tool_io[:24],
                turn_id=group_turn_id,
            )
        )

    while i < end:
        e = events[i]
        if e.kind in ("subagent_start", "subagent_progress"):
            flush_group("subagent", [e])
            i += 1
            continue
        if e.kind == "plan_update":
            i += 1
            continue
        if e.kind != "tool_call":
            i += 1
            continue

        fam = e.tool_family
        if fam == "spawn_agent":
            flush_group(
                "subagent",
                [
                    Event(
                        id=e.id,
                        seq=e.seq,
                        ts=e.ts,
                        kind="subagent_start",
                        title=e.title,
                        child_session_id=e.child_session_id,
                        agent_path=e.agent_path,
                        status=e.status if e.status != "unknown" else "done",
                    )
                ],
            )
            i += 1
            continue

        if fam == "patch":
            group = [e]
            j = i + 1
            while j < end:
                ej = events[j]
                if ej.kind == "tool_result":
                    # results already applied to call via call_id; skip
                    j += 1
                    continue
                if ej.kind == "tool_call" and ej.tool_family == "patch":
                    group.append(ej)
                    j += 1
                    continue
                if ej.kind in ("reasoning", "agent_message"):
                    j += 1
                    continue
                break
            flush_group("edit", group)
            i = j
            continue

        if fam == "command":
            cmd = e.command or ""
            k = classify_command(cmd)
            group = [e]
            j = i + 1
            while j < end:
                ej = events[j]
                if ej.kind == "tool_result":
                    j += 1
                    continue
                if ej.kind == "tool_call" and ej.tool_family == "command":
                    ck = classify_command(ej.command or "")
                    if ck == k:
                        group.append(ej)
                        j += 1
                        continue
                    break
                if ej.kind in ("reasoning",):
                    j += 1
                    continue
                break
            flush_group(
                k if k in ("explore", "verify", "command") else "command",
                group,
            )
            i = j
            continue

        if fam in ("wait", "write_stdin"):
            i += 1
            continue
        flush_group("command", [e])
        i += 1

    nodes = merge_adjacent_clusters(nodes)
    nodes = dedupe_subagents(nodes)

    # Cap routine work per turn after merge/dedupe. Subagents and failures are
    # true branches, so keep every one as a direct child; otherwise the metro
    # view cannot draw them and a run with several agents appears to have one.
    # Routine overflow remains reachable through a cluster in the inspector.
    if len(nodes) > 6:
        required_ids = {
            node.id
            for node in nodes
            if node.kind == "subagent" or node.status == "failed"
        }
        routine_slots = max(0, 5 - len(required_ids))
        selected_routine_ids: set[str] = set()
        # Select routine nodes with a small ordered loop, then restore the full
        # original order below.
        for node in nodes:
            if node.id in required_ids:
                continue
            if len(selected_routine_ids) >= routine_slots:
                break
            selected_routine_ids.add(node.id)
        head_ids = required_ids | selected_routine_ids
        head = [node for node in nodes if node.id in head_ids]
        rest = [node for node in nodes if node.id not in head_ids]
        if not rest:
            return head, []
        files: list[str] = []
        sample_cmds: list[str] = []
        tool_io: list[dict[str, Any]] = []
        tc = 0
        fails = any(n.status == "failed" for n in rest)
        for n in rest:
            files.extend(n.files)
            tc += n.tool_calls
            sample_cmds.extend(n.sample_commands)
            tool_io.extend(n.tool_io)
        # Depth so nested work is visually indented under the cluster.
        for n in rest:
            n.depth_hint = max(n.depth_hint, 2)
        cluster = GraphNode(
            id=f"{id_prefix}_cluster",
            kind="cluster",
            # Title: group count first, tool total second — UI parses carefully.
            title=f"…+{len(rest)} more work groups ({tc} tools)",
            status="failed" if fails else "done",
            ts_start=rest[0].ts_start,
            ts_end=rest[-1].ts_end,
            tool_calls=tc,
            files=list(dict.fromkeys(files))[:12],
            sample_commands=list(dict.fromkeys(sample_cmds))[:8],
            summary_text=(
                f"{len(rest)} collapsed work groups · {tc} tool call"
                f"{'' if tc == 1 else 's'}"
            ),
            children=[n.id for n in rest],
            depth_hint=1,
            tool_io=tool_io[:24],
            turn_id=inherited_turn_id
            or next((n.turn_id for n in rest if n.turn_id), None),
        )
        return head + [cluster], rest
    return nodes, []


_PLAN_VERIFICATION_TOKENS = frozenset(
    {
        "build",
        "check",
        "compile",
        "lint",
        "test",
        "validate",
        "verification",
        "verify",
    }
)


def plan_step_is_verification(title: str | None) -> bool:
    """True when a plan title clearly describes checks, tests, or builds."""
    return bool(plan_step_tokens(title) & _PLAN_VERIFICATION_TOKENS)


def trailing_verification_start(
    events: list[Event], end: int, *, lower_bound: int = 0
) -> int | None:
    """Start of the consecutive verification-tool block ending before ``end``.

    Plan snapshots sometimes jump from pending straight to completed. Recover
    only the final check/build block; never absorb edits or exploration.
    """
    start: int | None = None
    for position in range(end - 1, lower_bound - 1, -1):
        event = events[position]
        if event.kind == "tool_call":
            if event.tool_family in ("wait", "write_stdin"):
                continue
            if (
                event.tool_family == "command"
                and classify_command(event.command or "") == "verify"
            ):
                start = position
                continue
            if start is not None:
                break
            return None
        if event.kind in ("user_message", "task_start", "turn_abort") and start is not None:
            break
    return start


def is_highlight_turn(node: GraphNode, by_id: dict[str, GraphNode]) -> bool:
    """Turns with tools, failures, or subagents (highlights mode)."""
    if node.kind != "turn":
        return True
    if node.status == "failed":
        return True
    if node.tool_calls > 0:
        return True
    kids = [by_id[c] for c in node.children if c in by_id]
    if any(k.kind == "subagent" or k.status == "failed" for k in kids):
        return True
    return False


def apply_highlights(
    nodes: list[GraphNode], spine: list[str]
) -> tuple[list[GraphNode], list[str], int]:
    """Filter spine to highlight turns; drop orphan children of hidden turns."""
    by_id = {n.id: n for n in nodes}
    kept_spine: list[str] = []
    kept_ids: set[str] = set()
    omitted = 0

    def keep_tree(nid: str) -> None:
        """Keep a node and all nested descendants (e.g. cluster → work groups)."""
        if nid in kept_ids:
            return
        kept_ids.add(nid)
        node = by_id.get(nid)
        if not node:
            return
        for cid in node.children:
            keep_tree(cid)

    for sid in spine:
        node = by_id.get(sid)
        if node is None:
            continue
        if node.kind == "goal":
            kept_spine.append(sid)
            # The goal points at every turn. Keeping its full tree here would
            # put filtered Q&A turns back into the payload and its stats.
            kept_ids.add(sid)
            continue
        if node.kind == "compact":
            kept_spine.append(sid)
            keep_tree(sid)
            continue
        if node.kind == "turn" and not is_highlight_turn(node, by_id):
            omitted += 1
            continue
        kept_spine.append(sid)
        keep_tree(sid)

    filtered_nodes = [n for n in nodes if n.id in kept_ids]
    for n in filtered_nodes:
        n.children = [c for c in n.children if c in kept_ids]
    return filtered_nodes, kept_spine, omitted


def build_graph(
    session: SessionRef,
    events: list[Event],
    *,
    highlights: bool = False,
) -> tuple[list[GraphNode], list[str], dict]:
    nodes: list[GraphNode] = []
    spine: list[str] = []

    # Goal — use full first user message when available (not the 100-char list title).
    first_user = next((e for e in events if e.kind == "user_message"), None)
    if first_user and (first_user.text or "").strip():
        goal_title = first_user.text.strip()
    else:
        goal_title = session.title or (first_user.title if first_user else "(no user message)")
    goal = GraphNode(
        id="goal",
        kind="goal",
        title=goal_title,
        status="active" if session.in_progress else "done",
        ts_start=session.started_at or (events[0].ts if events else ""),
        ts_end=session.updated_at,
        depth_hint=0,
    )
    nodes.append(goal)
    spine.append(goal.id)

    # Empty plan_update payloads (0 steps) are ignored: they do not form a spine
    # and must not open/close work windows mid-run.
    plan_events = [e for e in events if e.kind == "plan_update" and e.plan_steps]
    use_plan = bool(plan_events)

    if use_plan:
        status_map = {
            "completed": "done",
            "in_progress": "active",
            "pending": "unknown",
            "cancelled": "abandoned",
            "canceled": "abandoned",
        }
        event_positions = {id(event): index for index, event in enumerate(events)}
        periods = split_plan_periods(events)
        period_starts = [event_positions[id(period[0])] for period in periods]
        claimed_positions = {
            event_positions[id(event)] for period in periods for event in period
        }
        spine_order: dict[str, float] = {}
        next_plan_index = 0

        for period_index, period_events in enumerate(periods):
            period_start = period_starts[period_index]
            period_end = (
                period_starts[period_index + 1]
                if period_index + 1 < len(period_starts)
                else len(events)
            )
            # Prefer the fullest snapshot, and the latest one when lengths tie.
            best = max(period_events, key=lambda e: (len(e.plan_steps or []), e.seq))
            spine_titles = [
                str(step.get("step") or f"step {i}")
                for i, step in enumerate(best.plan_steps or [])
            ]
            alias_sets = build_plan_step_alias_sets(spine_titles, period_events)
            plan_positions = [
                (event_positions[id(event)], event) for event in period_events
            ]

            plan_nodes: list[GraphNode] = []
            for step_index, step in enumerate(best.plan_steps or []):
                title = spine_titles[step_index]
                aliases = alias_sets[step_index]
                state = step.get("status") or "unknown"
                for event in period_events:
                    matched = plan_step_status_in_event(event, aliases)
                    if matched is not None:
                        state = matched
                if period_index + 1 < len(periods) and state == "in_progress":
                    state = "cancelled"
                node_id = f"plan_{next_plan_index}"
                next_plan_index += 1
                node = GraphNode(
                    id=node_id,
                    kind="plan_step",
                    title=one_line(title, 80),
                    status=status_map.get(state, "unknown"),
                    ts_start=best.ts,
                    ts_end=None,
                    depth_hint=0,
                )
                nodes.append(node)
                plan_nodes.append(node)
                spine.append(node_id)
                spine_order[node_id] = period_start + step_index / 100.0

            inferred_final_start: int | None = None
            if plan_nodes and plan_step_is_verification(spine_titles[-1]):
                final_aliases = alias_sets[-1]
                final_was_active = any(
                    plan_step_status_in_event(event, final_aliases) == "in_progress"
                    for _, event in plan_positions
                )
                completion_position = next(
                    (
                        position
                        for position, event in plan_positions
                        if plan_step_status_in_event(event, final_aliases)
                        in ("completed", "cancelled", "canceled")
                    ),
                    None,
                )
                if not final_was_active and completion_position is not None:
                    inferred_final_start = trailing_verification_start(
                        events, completion_position, lower_bound=period_start
                    )

            for step_index, node in enumerate(plan_nodes):
                aliases = alias_sets[step_index]
                active_positions = [
                    position
                    for position, event in plan_positions
                    if plan_step_status_in_event(event, aliases) == "in_progress"
                ]
                if active_positions:
                    start = active_positions[0] + 1
                elif step_index == len(plan_nodes) - 1 and inferred_final_start is not None:
                    start = inferred_final_start
                else:
                    continue
                end = period_end
                for position, event in plan_positions:
                    if position < start:
                        continue
                    state = plan_step_status_in_event(event, aliases)
                    another_active = plan_event_has_other_active_step(event, aliases)
                    if state in ("completed", "cancelled", "canceled") or (
                        state != "in_progress" and another_active
                    ):
                        end = position
                        break
                if step_index < len(plan_nodes) - 1 and inferred_final_start is not None:
                    end = min(end, inferred_final_start)

                claimed_positions.update(range(start, end))
                step_turn_id = enclosing_turn_id(events, start, end)
                node.turn_id = step_turn_id
                children, nested = compress_window(
                    events, start, end, node.id, node.id, turn_id=step_turn_id
                )
                node.children = [child.id for child in children]
                node.tool_calls = sum(
                    1 for event in events[start:end] if event.kind == "tool_call"
                )
                node.files = list(
                    dict.fromkeys(path for child in children + nested for path in child.files)
                )[:12]
                if start < len(events):
                    node.ts_start = events[start].ts or node.ts_start
                if end > start:
                    node.ts_end = events[end - 1].ts
                nodes.extend(children)
                nodes.extend(nested)

        # Keep work before a plan starts or after it ends. This is common when
        # a user resumes a task without publishing another plan snapshot.
        extra_turn_index = 0
        for turn_start, turn_end, user_event in segment_turns(events):
            unclaimed = [
                events[position]
                for position in range(turn_start, turn_end)
                if position not in claimed_positions
            ]
            has_work = any(
                event.kind in ("tool_call", "subagent_start", "subagent_progress")
                for event in unclaimed
            )
            if not has_work:
                continue
            extra_turn_index += 1
            node_id = f"turn_extra_{extra_turn_index}"
            body = (user_event.text or "").strip() if user_event else ""
            title = body or (user_event.title if user_event else "Work outside plan")
            turn_id = enclosing_turn_id(events, turn_start, turn_end)
            children, nested = compress_window(
                unclaimed, 0, len(unclaimed), node_id, node_id, turn_id=turn_id
            )
            node = GraphNode(
                id=node_id,
                kind="turn",
                title=title,
                status="done",
                ts_start=(user_event.ts if user_event else unclaimed[0].ts),
                ts_end=unclaimed[-1].ts,
                tool_calls=sum(1 for event in unclaimed if event.kind == "tool_call"),
                files=list(
                    dict.fromkeys(path for child in children + nested for path in child.files)
                )[:12],
                children=[child.id for child in children],
                depth_hint=0,
                turn_id=turn_id,
            )
            nodes.append(node)
            nodes.extend(children)
            nodes.extend(nested)
            spine.append(node_id)
            spine_order[node_id] = float(turn_start)

        ordered_spine = sorted(spine[1:], key=lambda node_id: spine_order[node_id])
        spine = [goal.id] + ordered_spine
        goal.children = ordered_spine
    else:
        turns = segment_turns(events)
        turn_i = 0
        for start, end, user_ev in turns:
            window = events[start:end]
            tool_calls = [e for e in window if e.kind == "tool_call"]
            subagents = [
                e
                for e in window
                if e.kind in ("subagent_start", "subagent_progress")
                or e.tool_family == "spawn_agent"
            ]
            if user_ev is None and not tool_calls and not subagents:
                for e in window:
                    if e.kind == "compact":
                        nid = f"compact_{e.seq}"
                        nodes.append(
                            GraphNode(
                                id=nid,
                                kind="compact",
                                title="context compacted",
                                status="ok",
                                ts_start=e.ts,
                                ts_end=e.ts,
                            )
                        )
                        spine.append(nid)
                        goal.children.append(nid)
                continue

            turn_i += 1
            if user_ev is None:
                title = "Preamble (before first user message)"
                ts0 = window[0].ts if window else ""
            else:
                # Full user message for the macOS detail panel (map uses StationTitle/AI shorteners).
                body = (user_ev.text or "").strip()
                title = body if body else (user_ev.title or "(empty user message)")
                ts0 = user_ev.ts

            # Prefer the full agent reply over task_complete's last_agent_message,
            # which is often truncated when stored on the event.
            summary = None
            for e in reversed(window):
                if e.kind == "agent_message" and (e.text or e.title):
                    summary = e.text or e.title
                    break
            if summary is None:
                for e in reversed(window):
                    if e.kind == "task_end" and (e.text or e.title):
                        summary = e.text or e.title
                        break

            failed = any(e.status == "failed" for e in window)
            aborted = any(e.status in ("aborted", "abandoned") for e in window)
            still_active = any(e.kind == "task_start" for e in window) and not any(
                e.kind == "task_end" for e in window
            )
            if failed:
                status = "failed"
            elif aborted:
                status = "aborted"
            elif still_active:
                status = "active"
            else:
                status = "done"

            tid = f"turn_{turn_i}"
            turn_uuid = enclosing_turn_id(events, start, end)
            tnode = GraphNode(
                id=tid,
                kind="turn",
                title=title,
                status=status,
                ts_start=ts0,
                ts_end=window[-1].ts if window else None,
                tool_calls=len(tool_calls),
                # Keep a longer outcome blurb for the inspector (multi-paragraph OK).
                summary_text=(
                    summary.strip()[:8_000]
                    if isinstance(summary, str) and summary.strip()
                    else None
                ),
                depth_hint=0,
                turn_id=turn_uuid,
            )

            children, nested = compress_window(
                events, start, end, tid, tid, turn_id=turn_uuid
            )
            for e in window:
                if e.kind == "compact":
                    children.append(
                        GraphNode(
                            id=f"compact_{e.seq}",
                            kind="compact",
                            title="context compacted",
                            status="ok",
                            ts_start=e.ts,
                            ts_end=e.ts,
                            depth_hint=1,
                            turn_id=turn_uuid or e.turn_id,
                        )
                    )

            tnode.children = [c.id for c in children]
            # Files from visible children + anything nested under clusters
            all_work = children + nested
            tnode.files = list(
                dict.fromkeys(f for c in all_work for f in c.files)
            )[:12]
            nodes.append(tnode)
            nodes.extend(children)
            nodes.extend(nested)
            spine.append(tid)
            goal.children.append(tid)

    nodes = dedupe_graph_subagents(nodes)
    omitted_turns = 0
    full_turn_count = sum(1 for n in nodes if n.kind == "turn")
    if highlights and not use_plan:
        nodes, spine, omitted_turns = apply_highlights(nodes, spine)

    stats = {
        "raw_lines_approx": None,
        "normalized_events": len(events),
        "node_count": len(nodes),
        "spine_count": len(spine),
        "turn_count": sum(1 for n in nodes if n.kind == "turn"),
        "turn_count_full": full_turn_count,
        "highlights_omitted": omitted_turns,
        "subagent_count": sum(1 for n in nodes if n.kind == "subagent"),
        "plan_steps": sum(1 for n in nodes if n.kind == "plan_step"),
        "tool_calls": sum(1 for e in events if e.kind == "tool_call"),
        "user_messages": sum(1 for e in events if e.kind == "user_message"),
        "used_plan_spine": use_plan,
        "highlights": highlights,
        "failed_tools": sum(1 for e in events if e.kind == "tool_call" and e.status == "failed"),
        "ok_tools": sum(1 for e in events if e.kind == "tool_call" and e.status == "ok"),
    }
    return nodes, spine, stats


# Soft caps so the filmstrip stays scannable (full patches remain on tool_io / disk).
MAX_DISK_TOUCHES = 500
MAX_DISK_FILES = 120
MAX_DISK_BODY = 8_000


def build_disk_index(nodes: list[GraphNode]) -> dict[str, Any]:
    """Session-scoped index of apply_patch file touches for the Disk filmstrip.

    Each touch points back at a graph node + tool_io seq/call_id so the UI can
    load the patch body from the node without bloating every station.
    """
    touches: list[dict[str, Any]] = []
    overflow = 0
    all_paths: set[str] = set()
    op_counts = {"add": 0, "update": 0, "delete": 0}
    # Compression can expose the same tool call through multiple graph nodes
    # (for example a cluster plus its nested edit node, or overlapping plan
    # phases). Track the physical call + operation ordinal so it is counted once
    # while still allowing one patch to mention the same path more than once.
    seen_physical_touches: set[tuple[str, str, str, str, int]] = set()

    # Preserve graph order (spine-ish): goal children first, then the rest.
    ordered = list(nodes)
    for node in ordered:
        patch_entries = [
            entry
            for entry in node.tool_io
            if (entry.get("family") == "patch")
            or (
                isinstance(entry.get("command"), str)
                and "patch" in entry["command"].lower()
            )
            or (
                isinstance(entry.get("input"), str)
                and "***" in entry["input"]
                and "File:" in entry["input"]
            )
        ]
        # Also surface edit-node files when tool_io was empty/stripped.
        if not patch_entries and node.kind == "edit" and node.files:
            for path in node.files:
                all_paths.add(path)
                op_counts["update"] += 1
                if len(touches) >= MAX_DISK_TOUCHES:
                    overflow += 1
                    continue
                touches.append(
                    {
                        "id": f"touch_{node.id}_{path}",
                        "seq": None,
                        "call_id": None,
                        "ts": node.ts_start,
                        "node_id": node.id,
                        "path": path,
                        "op": "update",
                        "status": node.status,
                        "body": None,
                    }
                )
            continue

        for entry in patch_entries:
            raw_input = entry.get("input") or ""
            ops = parse_apply_patch(raw_input) if raw_input else []
            # tool_io keeps a capped patch preview, while node.files comes from
            # the full tool input. Add paths whose headers fell past that cap so
            # the Disk view does not lose later files from a large patch.
            parsed_paths = {op.get("path") for op in ops if op.get("path")}
            entry_files = entry.get("files")
            fallback_files = entry_files if isinstance(entry_files, list) else node.files
            ops.extend(
                {"op": "update", "path": path, "body": ""}
                for path in fallback_files
                if path and path not in parsed_paths
            )
            for op_index, op in enumerate(ops):
                body = op.get("body") or ""
                if len(body) > MAX_DISK_BODY:
                    body = body[:MAX_DISK_BODY] + "\n…"
                path = op.get("path") or ""
                if not path:
                    continue
                seq = entry.get("seq")
                call_id = entry.get("call_id")
                if seq is not None:
                    source_kind, source_id = "seq", str(seq)
                elif call_id:
                    source_kind, source_id = "call", str(call_id)
                else:
                    source_kind, source_id = "node", node.id
                physical_key = (
                    source_kind,
                    source_id,
                    op.get("op") or "update",
                    path,
                    op_index,
                )
                if source_kind != "node" and physical_key in seen_physical_touches:
                    continue
                seen_physical_touches.add(physical_key)
                operation = op.get("op") or "update"
                all_paths.add(path)
                if operation in op_counts:
                    op_counts[operation] += 1
                if len(touches) >= MAX_DISK_TOUCHES:
                    overflow += 1
                    continue
                touch_id = f"touch_{source_kind}_{source_id}_{op_index}_{path}"
                touches.append(
                    {
                        "id": touch_id,
                        "seq": seq,
                        "call_id": call_id,
                        "ts": node.ts_start,
                        "node_id": node.id,
                        "path": path,
                        "op": operation,
                        "status": entry.get("status") or node.status,
                        # Bounded body so Disk mode can show a diff without
                        # re-scanning the rollout when tool_io still holds it.
                        "body": body or None,
                    }
                )

    # Aggregate per unique path (first/last touch, op multiset).
    by_path: dict[str, dict[str, Any]] = {}
    for touch in touches:
        path = touch["path"]
        bucket = by_path.get(path)
        if bucket is None:
            by_path[path] = {
                "path": path,
                "ops": [touch["op"]],
                "first_ts": touch.get("ts"),
                "last_ts": touch.get("ts"),
                "touch_count": 1,
                "node_ids": [touch["node_id"]],
                "status": touch.get("status"),
            }
        else:
            bucket["ops"].append(touch["op"])
            bucket["touch_count"] += 1
            if touch.get("ts"):
                bucket["last_ts"] = touch["ts"]
            if touch["node_id"] not in bucket["node_ids"]:
                bucket["node_ids"].append(touch["node_id"])
            if touch.get("status") == "failed":
                bucket["status"] = "failed"

    files = sorted(
        by_path.values(),
        key=lambda item: (item.get("last_ts") or "", item["path"]),
    )
    if len(files) > MAX_DISK_FILES:
        files = files[:MAX_DISK_FILES]
    files_overflow = max(0, len(all_paths) - len(files))

    return {
        "touches": touches,
        "files": files,
        "touches_overflow": overflow,
        "files_overflow": files_overflow,
        "file_count": len(all_paths),
        "touch_count": len(touches) + overflow,
        "add_count": op_counts["add"],
        "update_count": op_counts["update"],
        "delete_count": op_counts["delete"],
    }


def fmt_time(ts: str | None) -> str:
    if not ts:
        return "??:??"
    try:
        # 2026-02-09T13:59:04.585Z
        dt = datetime.fromisoformat(ts.replace("Z", "+00:00"))
        return dt.strftime("%m-%d %H:%M")
    except ValueError:
        return ts[11:16] if len(ts) >= 16 else ts


STATUS_GLYPH = {
    "done": "✓",
    "ok": "✓",
    "failed": "✗",
    "active": "●",
    "abandoned": "○",
    "unknown": "·",
    "aborted": "!",
}

KIND_GLYPH = {
    "goal": "◎",
    "turn": "▸",
    "plan_step": "▣",
    "explore": "⌕",
    "edit": "✎",
    "verify": "⚙",
    "command": "$",
    "subagent": "⎇",
    "outcome": "◆",
    "compact": "⋮",
    "cluster": "…",
}


def render_tree(
    session: SessionRef,
    nodes: list[GraphNode],
    spine: list[str],
    stats: dict,
    *,
    max_turns: int | None = None,
    show_children: bool = True,
) -> str:
    by_id = {n.id: n for n in nodes}
    lines: list[str] = []
    cwd = session.cwd or "?"
    lines.append("┌─ Codex Run Graph " + "─" * 50)
    lines.append(f"│ id       {session.session_id}")
    lines.append(f"│ cwd      {cwd}")
    lines.append(f"│ branch   {session.branch or '—'}")
    lines.append(
        f"│ when     {fmt_time(session.started_at)} → {fmt_time(session.updated_at)}"
    )
    lines.append(f"│ title    {one_line(session.title, 90)}")
    mode = "plan" if stats.get("used_plan_spine") else "turns"
    if stats.get("highlights"):
        mode += "+highlights"
    lines.append(
        f"│ stats    events={stats['normalized_events']}  tools={stats['tool_calls']}  "
        f"users={stats['user_messages']}  nodes={stats['node_count']}  "
        f"spine={stats['spine_count']}  "
        f"spine_mode={mode}"
    )
    lines.append(
        f"│ tools    ok={stats.get('ok_tools', 0)}  "
        f"failed={stats.get('failed_tools', 0)}  "
        f"subagents={stats.get('subagent_count', 0)}"
    )
    if stats.get("highlights") and stats.get("highlights_omitted"):
        lines.append(
            f"│ filter   highlights: showing {stats.get('turn_count', 0)}/"
            f"{stats.get('turn_count_full', 0)} turns "
            f"(omitted {stats.get('highlights_omitted')} Q&A-only)"
        )
    if session.thread_source != "user":
        lines.append(
            f"│ thread   {session.thread_source}  parent={session.parent_session_id}"
        )
    lines.append("│")

    # spine nodes except goal handled with children
    goal = by_id.get("goal")
    if goal:
        g = STATUS_GLYPH.get(goal.status, "·")
        lines.append(f"│ {KIND_GLYPH['goal']} [goal] {g} {one_line(goal.title, 100)}")
        lines.append("│")

    spine_body = [s for s in spine if s != "goal"]
    if max_turns is not None:
        # keep first/last slices if long
        turns = [s for s in spine_body if by_id.get(s) and by_id[s].kind == "turn"]
        if len(turns) > max_turns:
            keep = set(turns[: max_turns // 2] + turns[-(max_turns - max_turns // 2) :])
            # filter spine_body
            new_body = []
            elided = 0
            for s in spine_body:
                n = by_id.get(s)
                if n and n.kind == "turn" and s not in keep:
                    elided += 1
                    continue
                if elided and (not n or n.kind != "turn" or s in keep):
                    if elided:
                        new_body.append(f"__elide_{elided}")
                        elided = 0
                new_body.append(s)
            if elided:
                new_body.append(f"__elide_{elided}")
            spine_body = new_body

    for idx, sid in enumerate(spine_body):
        if sid.startswith("__elide_"):
            n = int(sid.split("_")[-1])
            lines.append(f"│")
            lines.append(f"│    ⋮  … {n} turns omitted (use --all) …")
            lines.append(f"│")
            continue
        node = by_id.get(sid)
        if not node:
            continue
        is_last = idx == len(spine_body) - 1
        branch = "└─" if is_last else "├─"
        glyph = KIND_GLYPH.get(node.kind, "•")
        st = STATUS_GLYPH.get(node.status, "·")
        t = fmt_time(node.ts_start)
        extra = ""
        if node.tool_calls:
            extra += f"  tools={node.tool_calls}"
        if node.files:
            extra += f"  files={len(node.files)}"
        lines.append(
            f"│ {branch}{glyph} [{node.kind}] {st} {t}  {one_line(node.title, 100)}{extra}"
        )

        if show_children and node.children:
            kids = [by_id[c] for c in node.children if c in by_id]
            for ki, kid in enumerate(kids):
                last_k = ki == len(kids) - 1
                stem = "   " if is_last else "│  "
                kb = "└─" if last_k else "├─"
                kg = KIND_GLYPH.get(kid.kind, "•")
                ks = STATUS_GLYPH.get(kid.status, "·")
                detail = ""
                if kid.kind == "edit" and kid.files:
                    detail = "  (" + ", ".join(Path(f).name for f in kid.files[:4])
                    if len(kid.files) > 4:
                        detail += f" +{len(kid.files)-4}"
                    detail += ")"
                lines.append(
                    f"│ {stem}{kb}{kg} [{kid.kind}] {ks} {kid.title}{detail}"
                )
                if kid.sample_commands and kid.kind in ("command", "verify"):
                    pad = "   " if is_last else "│  "
                    pad2 = "   " if last_k else "│  "
                    for cmd in kid.sample_commands[:2]:
                        lines.append(f"│ {pad}{pad2}  $ {cmd}")

        # slim outcome line
        if node.summary_text and node.kind == "turn" and node.tool_calls:
            stem = "   " if is_last else "│  "
            lines.append(
                f"│ {stem}  ↳ {one_line(node.summary_text, 90)}"
            )

    lines.append("│")
    lines.append("└" + "─" * 58)
    return "\n".join(lines)


MARKDOWN_STATUS = {
    "done": "Completed",
    "ok": "Completed",
    "failed": "Failed",
    "active": "Active",
    "abandoned": "Abandoned",
    "aborted": "Aborted",
    "unknown": "Unknown",
}


def _markdown_table_text(value: Any) -> str:
    text = "—" if value is None or value == "" else str(value)
    return text.replace("|", "\\|").replace("\r", " ").replace("\n", " ")


def _markdown_inline_code(value: str) -> str:
    value = " ".join(value.split())
    if "`" not in value:
        return f"`{value}`"
    return f"`` {value} ``"


def _markdown_quote(value: str, *, limit: int = 1_600) -> list[str]:
    text = value.strip()
    if len(text) > limit:
        text = text[: limit - 1].rstrip() + "…"
    return [f"> {line}" if line else ">" for line in text.splitlines()]


def _markdown_fence(value: str, language: str = "text", *, limit: int = 2_000) -> list[str]:
    text = value.strip()
    if len(text) > limit:
        text = text[: limit - 1].rstrip() + "…"
    longest = max((len(run) for run in re.findall(r"`+", text)), default=0)
    fence = "`" * max(3, longest + 1)
    return [f"{fence}{language}", text, fence]


def _mermaid_id(node_id: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9_]", "_", node_id)
    if not cleaned:
        return "n"
    if cleaned[0].isdigit():
        return f"n_{cleaned}"
    return cleaned


def _mermaid_label(text: str, limit: int = 48) -> str:
    label = one_line(text, limit)
    return (
        label.replace("\\", "\\\\")
        .replace('"', "'")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace("[", "(")
        .replace("]", ")")
        .replace("{", "(")
        .replace("}", ")")
        .replace("#", "")
    )


def _markdown_mermaid(
    session: SessionRef,
    nodes: list[GraphNode],
    spine: list[str],
    *,
    max_turns: int | None = 24,
) -> list[str]:
    """Compact Mermaid flowchart of the spine and a few child edges."""
    by_id = {node.id: node for node in nodes}
    visible = _limited_spine(spine, by_id, max_turns)
    goal_id = next(
        (
            node_id
            for node_id in spine
            if node_id in by_id and by_id[node_id].kind == "goal"
        ),
        None,
    )
    if goal_id:
        visible.insert(0, goal_id)
    lines = [
        "```mermaid",
        "flowchart TD",
        "  %% Run map spine and primary child work",
    ]
    declared: set[str] = set()
    edge_count = 0
    max_nodes = 48
    max_edges = 80

    def ensure(node: GraphNode, ordinal: int | None = None) -> None:
        if node.id in declared or len(declared) >= max_nodes:
            return
        declared.add(node.id)
        status = MARKDOWN_STATUS.get(node.status, node.status.title())[:4].upper()
        kind = node.kind.replace("_", " ").title()
        prefix = f"{ordinal}. " if ordinal is not None else ""
        # Mermaid traditional string labels need <br/> for line breaks;
        # a literal "\n" sequence renders as the characters \n.
        label = f"{status} {kind}<br/>{prefix}{_mermaid_label(node.title)}"
        mid = _mermaid_id(node.id)
        if node.kind == "goal":
            lines.append(f'  {mid}(["{label}"])')
        elif node.kind == "subagent":
            lines.append(f'  {mid}{{{{"{label}"}}}}')
        elif node.status == "failed":
            lines.append(f'  {mid}["{label}"]:::failed')
        else:
            lines.append(f'  {mid}["{label}"]')

    spine_nodes: list[GraphNode] = []
    for node_id in visible:
        if node_id.startswith("__elide_"):
            continue
        node = by_id.get(node_id)
        if node:
            spine_nodes.append(node)

    ordinal = 0
    for index, node in enumerate(spine_nodes):
        if node.kind != "goal":
            ordinal += 1
        ensure(node, None if node.kind == "goal" else ordinal)
        if index + 1 < len(spine_nodes) and edge_count < max_edges:
            nxt = spine_nodes[index + 1]
            ensure(nxt, None if nxt.kind == "goal" else ordinal + (0 if nxt.kind == "goal" else 1))
            lines.append(f"  {_mermaid_id(node.id)} --> {_mermaid_id(nxt.id)}")
            edge_count += 1
        for child_id in node.children[:4]:
            child = by_id.get(child_id)
            if not child or len(declared) >= max_nodes:
                break
            ensure(child)
            if edge_count < max_edges:
                lines.append(f"  {_mermaid_id(node.id)} --> {_mermaid_id(child.id)}")
                edge_count += 1

    lines += [
        "  classDef failed fill:#3b1515,stroke:#f87171,color:#fecaca",
        "```",
        "",
        f"_Session `{session.session_id}` · {len(spine_nodes)} spine stations shown._",
    ]
    return lines


def _limited_spine(
    spine: list[str], by_id: dict[str, GraphNode], max_turns: int | None
) -> list[str]:
    body = [node_id for node_id in spine if node_id != "goal"]
    if max_turns is None:
        return body
    turns = [node_id for node_id in body if by_id.get(node_id) and by_id[node_id].kind == "turn"]
    if len(turns) <= max_turns:
        return body
    first_count = max_turns // 2
    keep = set(turns[:first_count] + turns[-(max_turns - first_count) :])
    result: list[str] = []
    omitted = 0
    for node_id in body:
        node = by_id.get(node_id)
        if node and node.kind == "turn" and node_id not in keep:
            omitted += 1
            continue
        if omitted:
            result.append(f"__elide_{omitted}")
            omitted = 0
        result.append(node_id)
    if omitted:
        result.append(f"__elide_{omitted}")
    return result


def render_markdown(
    session: SessionRef,
    nodes: list[GraphNode],
    spine: list[str],
    stats: dict,
    *,
    max_turns: int | None = 24,
    disk: dict[str, Any] | None = None,
) -> str:
    """Render a bounded, agent-friendly Markdown handoff for one Codex run."""
    by_id = {node.id: node for node in nodes}
    goal = by_id.get("goal") or next((node for node in nodes if node.kind == "goal"), None)
    lines = [
        "# Codex run handoff",
        "",
        "> Deterministic export of the run’s visible intent, actions, outcomes, and failure evidence.",
        "> Hidden reasoning and uncapped raw logs are intentionally excluded.",
        "",
        "## Session",
        "",
        "| Field | Value |",
        "| --- | --- |",
        f"| Session ID | {_markdown_table_text(session.session_id)} |",
        f"| Project | {_markdown_table_text(session.cwd)} |",
        f"| Branch | {_markdown_table_text(session.branch)} |",
        f"| Started | {_markdown_table_text(session.started_at)} |",
        f"| Updated | {_markdown_table_text(session.updated_at)} |",
        f"| Thread | {_markdown_table_text(session.thread_source)} |",
    ]
    if session.parent_session_id:
        lines.append(f"| Parent session | {_markdown_table_text(session.parent_session_id)} |")
    if session.agent_path:
        lines.append(f"| Agent path | {_markdown_table_text(session.agent_path)} |")

    mode = "plan steps" if stats.get("used_plan_spine") else "user turns"
    if stats.get("highlights"):
        mode += ", highlights only"
    lines += [
        "",
        "## Run summary",
        "",
        f"- Structure: **{mode}**",
        f"- Events normalized: **{stats.get('normalized_events', 0)}**",
        f"- Tool calls: **{stats.get('tool_calls', 0)}** "
        f"({stats.get('ok_tools', 0)} successful, {stats.get('failed_tools', 0)} failed)",
        f"- User messages: **{stats.get('user_messages', 0)}**",
        f"- Subagents: **{stats.get('subagent_count', 0)}**",
    ]
    omitted_highlights = stats.get("highlights_omitted", 0)
    if omitted_highlights:
        lines.append(
            f"- Filtering: **{omitted_highlights}** Q&A-only turn(s) omitted; export again with "
            "`--full` to include them."
        )

    if goal:
        lines += ["", "## Primary goal", ""]
        lines.extend(_markdown_quote(goal.title, limit=3_000))

    lines += ["", "## Map topology", ""]
    lines.extend(_markdown_mermaid(session, nodes, spine, max_turns=max_turns))

    lines += ["", "## Execution narrative", ""]
    visible_spine = _limited_spine(spine, by_id, max_turns)
    ordinal = 0
    for node_id in visible_spine:
        if node_id.startswith("__elide_"):
            omitted = int(node_id.rsplit("_", 1)[-1])
            lines += [f"_… {omitted} middle turn(s) omitted; use `--all` to include them._", ""]
            continue
        node = by_id.get(node_id)
        if not node:
            continue
        ordinal += 1
        label = node.kind.replace("_", " ").title()
        status = MARKDOWN_STATUS.get(node.status, node.status.title())
        lines += [
            f"### {ordinal}. {status} · {label} · {one_line(node.title, 110)}",
            "",
            f"- Time: `{node.ts_start or 'unknown'}`"
            + (f" → `{node.ts_end}`" if node.ts_end else ""),
            f"- Tool calls: **{node.tool_calls}**",
        ]
        if len(node.title.strip()) > 110 or "\n" in node.title:
            lines += ["- Request/context:", ""]
            lines.extend(_markdown_quote(node.title))
        if node.files:
            lines.append("- Files: " + ", ".join(_markdown_inline_code(path) for path in node.files))
        if node.sample_commands:
            lines.append("- Representative commands:")
            for command in node.sample_commands[:3]:
                lines.append(f"  - {_markdown_inline_code(one_line(command, 240))}")

        children = [by_id[child_id] for child_id in node.children if child_id in by_id]
        if children:
            lines += ["", "#### Work performed", ""]
            seen: set[str] = set()

            def append_child(child: GraphNode, depth: int = 0) -> None:
                if child.id in seen:
                    return
                seen.add(child.id)
                indent = "  " * depth
                child_status = MARKDOWN_STATUS.get(child.status, child.status.title())
                child_label = child.kind.replace("_", " ").title()
                metrics = f"; {child.tool_calls} tool call{'s' if child.tool_calls != 1 else ''}" if child.tool_calls else ""
                lines.append(
                    f"{indent}- **{child_status} · {child_label}:** {one_line(child.title, 140)}{metrics}"
                )
                if child.files:
                    lines.append(
                        f"{indent}  - Files: "
                        + ", ".join(_markdown_inline_code(path) for path in child.files)
                    )
                for command in child.sample_commands[:3]:
                    lines.append(
                        f"{indent}  - Command: {_markdown_inline_code(one_line(command, 240))}"
                    )
                for nested_id in child.children:
                    nested = by_id.get(nested_id)
                    if nested:
                        append_child(nested, depth + 1)

            for child in children:
                append_child(child)

        if node.summary_text:
            lines += ["", "#### Outcome", ""]
            lines.extend(_markdown_quote(node.summary_text, limit=2_000))
        lines.append("")

    failed_nodes = [node for node in nodes if node.status == "failed"]
    if failed_nodes:
        lines += ["## Failure evidence", ""]
        for node in failed_nodes[:12]:
            lines += [f"### {node.kind.replace('_', ' ').title()} · {one_line(node.title, 100)}", ""]
            evidence = [entry for entry in node.tool_io if entry.get("status") == "failed"]
            if not evidence:
                lines.append("- The normalized node is marked failed, but no bounded tool output was retained.")
            for entry in evidence[:4]:
                command = entry.get("command") or "(command unavailable)"
                lines += ["**Command**", ""]
                lines.extend(_markdown_fence(str(command), "sh", limit=1_000))
                output = entry.get("output")
                if output:
                    lines += ["", "**Output excerpt**", ""]
                    lines.extend(_markdown_fence(str(output), "text", limit=2_000))
                lines.append("")

    disk = disk or build_disk_index(nodes)
    disk_files = disk.get("files") or []
    if disk_files:
        lines += [
            "## Files changed on disk",
            "",
            f"- Touches: **{disk.get('touch_count', 0)}** "
            f"({disk.get('add_count', 0)} add · "
            f"{disk.get('update_count', 0)} update · "
            f"{disk.get('delete_count', 0)} delete)",
            f"- Unique files: **{disk.get('file_count', len(disk_files))}**",
            "",
        ]
        for entry in disk_files[:80]:
            path = entry.get("path") or ""
            ops = entry.get("ops") or []
            op_label = ",".join(dict.fromkeys(ops)) if ops else "update"
            count = entry.get("touch_count") or 1
            suffix = f" ×{count}" if count > 1 else ""
            lines.append(
                f"- `{op_label}` {_markdown_inline_code(path)}{suffix}"
            )
        if len(disk_files) > 80 or (disk.get("files_overflow") or 0) > 0:
            lines.append("- _… more files omitted_")
        lines.append("")
    else:
        touched_files = list(dict.fromkeys(path for node in nodes for path in node.files))
        if touched_files:
            lines += ["## Files referenced", ""]
            lines.extend(f"- {_markdown_inline_code(path)}" for path in touched_files)
            lines.append("")

    lines += [
        "## Provenance",
        "",
        f"- Source rollout: {_markdown_inline_code(session.rollout_path)}",
        "- Generated deterministically by `codex_run_graph.py --markdown`.",
        "- Tool inputs and outputs are bounded; consult the source rollout for complete logs.",
    ]
    return "\n".join(lines).rstrip() + "\n"


def write_output(text: str, destination: str | None) -> None:
    if destination:
        Path(destination).expanduser().write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text)


def rollout_snapshots(root: Path) -> list[tuple[Path, os.stat_result]]:
    """Return readable rollout paths with stable metadata, newest first."""
    snapshots: list[tuple[Path, os.stat_result]] = []
    try:
        for path in root.rglob("rollout-*.jsonl"):
            try:
                snapshots.append((path, path.stat()))
            except OSError:
                # Rollouts can be archived or pruned while a live scan runs.
                continue
    except OSError:
        # Keep any paths collected before an unreadable directory stopped rglob.
        pass
    snapshots.sort(key=lambda item: item[1].st_mtime, reverse=True)
    return snapshots


def find_default_rollout() -> Path | None:
    root = Path.home() / ".codex" / "sessions"
    if not root.is_dir():
        return None
    snapshots = rollout_snapshots(root)
    # prefer a substantial one
    for path, stat in snapshots:
        if stat.st_size > 500_000:
            return path
    return snapshots[0][0] if snapshots else None


def rollout_in_progress(path: Path, *, block_size: int = 64 * 1024) -> bool:
    """Read backward until the newest task boundary is found.

    Session listing reads only the file head for its title. Task state lives at
    the other end and an active turn can be much larger than that title window,
    so keep walking backward rather than guessing from mtime.
    """
    try:
        with path.open("rb") as fh:
            position = fh.seek(0, os.SEEK_END)
            leading_fragment = b""
            while position > 0:
                start = max(0, position - block_size)
                fh.seek(start)
                chunk = fh.read(position - start) + leading_fragment
                lines = chunk.split(b"\n")
                if start > 0:
                    leading_fragment = lines[0]
                    lines = lines[1:]
                else:
                    leading_fragment = b""

                for raw_line in reversed(lines):
                    if not raw_line.strip():
                        continue
                    try:
                        record = json.loads(raw_line)
                    except (json.JSONDecodeError, UnicodeDecodeError):
                        continue
                    if not isinstance(record, dict) or record.get("type") != "event_msg":
                        continue
                    payload = record.get("payload") or {}
                    if not isinstance(payload, dict):
                        continue
                    event_type = payload.get("type")
                    if event_type == "task_started":
                        return True
                    if event_type in ("task_complete", "turn_aborted"):
                        return False
                position = start
    except OSError:
        return False
    return False


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Render or export a Codex rollout run graph")
    ap.add_argument(
        "path",
        nargs="?",
        help="Path to rollout-*.jsonl (default: newest large session)",
    )
    ap.add_argument("--all", action="store_true", help="Show all turns (no elision)")
    ap.add_argument(
        "--highlights",
        action="store_true",
        help="Only turns with tools, failures, or subagents (default for display)",
    )
    ap.add_argument(
        "--full",
        action="store_true",
        help="Include Q&A-only turns (disables highlights filter)",
    )
    ap.add_argument(
        "--max-turns",
        type=int,
        default=24,
        help="Max turns to show when not --all (default 24)",
    )
    output_format = ap.add_mutually_exclusive_group()
    output_format.add_argument("--json", action="store_true", help="Dump graph JSON")
    output_format.add_argument(
        "--markdown",
        action="store_true",
        help="Export a bounded Markdown handoff suitable for another AI agent",
    )
    ap.add_argument(
        "-o",
        "--output",
        metavar="PATH",
        help="Write JSON or Markdown output to a file instead of stdout",
    )
    ap.add_argument(
        "--list",
        action="store_true",
        help="List recent rollouts and exit",
    )
    ap.add_argument(
        "--list-limit",
        type=int,
        default=30,
        help="Maximum sessions returned by --list (0 = all, default 30)",
    )
    args = ap.parse_args(argv)
    if args.max_turns < 1:
        ap.error("--max-turns must be at least 1")
    if args.list_limit < 0:
        ap.error("--list-limit must be 0 or greater")

    if args.list and args.markdown:
        ap.error("--markdown cannot be combined with --list")
    if args.output and not (args.json or args.markdown):
        ap.error("--output requires --json or --markdown")

    if args.list:
        root = Path.home() / ".codex" / "sessions"
        snapshots = rollout_snapshots(root)
        if args.list_limit > 0:
            snapshots = snapshots[: args.list_limit]
        if args.json:
            items = []
            for p, st in snapshots:
                # Cheap title: first user_message peek (first 256KB)
                title = None
                session_id = None
                cwd = None
                is_subagent = False
                saw_session_meta = False
                m = re.search(
                    r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})",
                    p.name,
                    re.I,
                )
                if m:
                    session_id = m.group(1)
                try:
                    with p.open(encoding="utf-8", errors="replace") as fh:
                        chunk = fh.read(512_000)
                    for line in chunk.splitlines():
                        try:
                            rec = json.loads(line)
                        except json.JSONDecodeError:
                            continue
                        if not isinstance(rec, dict):
                            continue
                        rtype = rec.get("type")
                        payload = rec.get("payload") or {}
                        if (
                            rtype == "session_meta"
                            and isinstance(payload, dict)
                            and not saw_session_meta
                        ):
                            saw_session_meta = True
                            session_id = payload.get("id") or session_id
                            cwd = payload.get("cwd") or cwd
                            source = payload.get("source")
                            is_subagent = (
                                payload.get("thread_source") == "subagent"
                                or (
                                    isinstance(source, dict)
                                    and "subagent" in source
                                )
                            )
                        if (
                            rtype == "event_msg"
                            and isinstance(payload, dict)
                            and payload.get("type") == "user_message"
                            and not title
                        ):
                            title = one_line(payload.get("message"), 120)
                        if title and session_id and cwd:
                            break
                except OSError:
                    pass
                items.append(
                    {
                        "path": str(p),
                        "session_id": session_id,
                        "title": title or p.name,
                        "cwd": cwd,
                        "is_subagent": is_subagent,
                        "in_progress": rollout_in_progress(p),
                        "size_kb": st.st_size // 1024,
                        "mtime": st.st_mtime,
                    }
                )
            text = json.dumps({"sessions": items}, indent=2) + "\n"
            try:
                write_output(text, args.output)
            except OSError as error:
                print(f"Could not write output: {error}", file=sys.stderr)
                return 1
            return 0
        for p, st in snapshots:
            sz = st.st_size // 1024
            print(f"{sz:6d}KB  {p}")
        return 0

    path = Path(args.path).expanduser() if args.path else find_default_rollout()
    if path is None or not path.is_file():
        print("No rollout file found. Pass a path to rollout-*.jsonl", file=sys.stderr)
        return 1

    # Highlights on by default unless --full; --highlights forces on
    use_highlights = not args.full
    if args.highlights:
        use_highlights = True

    try:
        session, events = parse_rollout(path)
    except (OSError, RolloutLimitError) as error:
        print(f"Could not parse rollout: {error}", file=sys.stderr)
        return 1
    nodes, spine, stats = build_graph(session, events, highlights=use_highlights)

    if args.json:
        payload = {
            "session": session.__dict__,
            "stats": stats,
            "spine": spine,
            "nodes": [n.__dict__ for n in nodes],
            "disk": build_disk_index(nodes),
        }
        try:
            write_output(json.dumps(payload, indent=2) + "\n", args.output)
        except OSError as error:
            print(f"Could not write output: {error}", file=sys.stderr)
            return 1
        return 0

    if args.markdown:
        text = render_markdown(
            session,
            nodes,
            spine,
            stats,
            max_turns=None if args.all else args.max_turns,
            disk=build_disk_index(nodes),
        )
        try:
            write_output(text, args.output)
        except OSError as error:
            print(f"Could not write output: {error}", file=sys.stderr)
            return 1
        return 0

    text = render_tree(
        session,
        nodes,
        spine,
        stats,
        max_turns=None if args.all else args.max_turns,
        show_children=True,
    )
    print(text)
    print(f"\nSource: {path}")
    if use_highlights:
        print("Mode: highlights (use --full for every user turn)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
