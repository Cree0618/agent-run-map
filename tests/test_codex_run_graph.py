import importlib.util
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch


MODULE_PATH = Path(__file__).parents[1] / "scripts" / "codex_run_graph.py"
SPEC = importlib.util.spec_from_file_location("codex_run_graph", MODULE_PATH)
assert SPEC and SPEC.loader
graph = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = graph
SPEC.loader.exec_module(graph)


class CodexRunGraphTests(unittest.TestCase):
    def write_rollout(self, records):
        temp = tempfile.TemporaryDirectory()
        path = Path(temp.name) / "rollout-2026-01-01T00-00-00-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl"
        path.write_text("\n".join(json.dumps(record) for record in records), encoding="utf-8")
        self.addCleanup(temp.cleanup)
        return path

    def test_first_session_meta_remains_canonical_for_subagent(self):
        path = self.write_rollout(
            [
                {
                    "timestamp": "2026-01-01T00:00:00Z",
                    "type": "session_meta",
                    "payload": {
                        "id": "child-id",
                        "thread_source": "subagent",
                        "parent_thread_id": "parent-id",
                        "agent_path": "/root/audit",
                    },
                },
                {
                    "timestamp": "2026-01-01T00:00:01Z",
                    "type": "session_meta",
                    "payload": {"id": "parent-id", "thread_source": "user"},
                },
            ]
        )

        session, _ = graph.parse_rollout(path)

        self.assertEqual(session.session_id, "child-id")
        self.assertEqual(session.thread_source, "subagent")
        self.assertEqual(session.parent_session_id, "parent-id")
        self.assertEqual(session.agent_path, "/root/audit")

    def test_valid_non_object_json_lines_are_ignored(self):
        path = self.write_rollout(
            [
                [],
                "noise",
                {
                    "timestamp": "2026-01-01T00:00:00Z",
                    "type": "session_meta",
                    "payload": {"id": "session-id"},
                },
            ]
        )

        session, events = graph.parse_rollout(path)

        self.assertEqual(session.session_id, "session-id")
        self.assertEqual(len(events), 1)

    def test_parse_rejects_oversized_rollout(self):
        path = self.write_rollout([{"type": "event_msg", "payload": {}}])
        with patch.object(graph, "MAX_ROLLOUT_BYTES", 1):
            with self.assertRaisesRegex(graph.RolloutLimitError, "safety limit"):
                graph.parse_rollout(path)

    def test_parse_rejects_oversized_jsonl_record(self):
        path = self.write_rollout([{"type": "event_msg", "payload": {"x": "large"}}])
        with patch.object(graph, "MAX_JSONL_LINE_CHARS", 10):
            with self.assertRaisesRegex(graph.RolloutLimitError, "line limit"):
                graph.parse_rollout(path)

    def test_session_listing_ignores_non_object_json_lines(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            home = Path(temp_dir)
            sessions = home / ".codex" / "sessions" / "2026" / "01" / "01"
            sessions.mkdir(parents=True)
            rollout = sessions / "rollout-2026-01-01T00-00-00-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl"
            rollout.write_text(
                "\n".join(
                    [
                        json.dumps([]),
                        json.dumps("noise"),
                        json.dumps(
                            {
                                "type": "session_meta",
                                "payload": {
                                    "id": "session-id",
                                    "cwd": "/tmp/project",
                                    "thread_source": "subagent",
                                    "source": {"subagent": {"other": "guardian"}},
                                },
                            }
                        ),
                    ]
                ),
                encoding="utf-8",
            )

            stdout = StringIO()
            with patch.object(graph.Path, "home", return_value=home), redirect_stdout(stdout):
                status = graph.main(["--list", "--json"])

            payload = json.loads(stdout.getvalue())
            self.assertEqual(status, 0)
            self.assertEqual(payload["sessions"][0]["session_id"], "session-id")
            self.assertTrue(payload["sessions"][0]["is_subagent"])

    def test_invalid_duration_does_not_abort_parse(self):
        path = self.write_rollout(
            [
                {
                    "timestamp": "2026-01-01T00:00:00Z",
                    "type": "event_msg",
                    "payload": {
                        "type": "task_complete",
                        "last_agent_message": "Done",
                        "duration_ms": "unknown",
                    },
                }
            ]
        )

        _, events = graph.parse_rollout(path)

        self.assertEqual(events[0].title, "Done")

    def test_session_in_progress_tracks_task_boundaries(self):
        start = {
            "timestamp": "2026-01-01T00:00:00Z",
            "type": "event_msg",
            "payload": {"type": "task_started", "turn_id": "turn-1"},
        }
        complete = {
            "timestamp": "2026-01-01T00:00:01Z",
            "type": "event_msg",
            "payload": {"type": "task_complete", "turn_id": "turn-1"},
        }
        aborted = {
            "timestamp": "2026-01-01T00:00:01Z",
            "type": "event_msg",
            "payload": {"type": "turn_aborted"},
        }

        running, _ = graph.parse_rollout(self.write_rollout([start]))
        finished, _ = graph.parse_rollout(self.write_rollout([start, complete]))
        stopped, _ = graph.parse_rollout(self.write_rollout([start, aborted]))

        self.assertTrue(running.in_progress)
        self.assertFalse(finished.in_progress)
        self.assertFalse(stopped.in_progress)

    def test_js_command_decoder_preserves_unicode(self):
        name, command = graph.unwrap_js_tool_call(
            'const r = await tools.exec_command({cmd:"printf \\"Příliš žluťoučký\\n\\""})'
        )

        self.assertEqual(name, "exec_command")
        self.assertEqual(command, 'printf "Příliš žluťoučký\n"')

    def test_latest_equally_full_plan_snapshot_supplies_statuses(self):
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        events = [
            graph.Event(
                id="e0",
                seq=0,
                ts="2026-01-01T00:00:00Z",
                kind="plan_update",
                title="initial",
                plan_steps=[{"id": "0", "step": "Audit", "status": "in_progress"}],
            ),
            graph.Event(
                id="e1",
                seq=1,
                ts="2026-01-01T00:01:00Z",
                kind="plan_update",
                title="finished",
                plan_steps=[{"id": "0", "step": "Audit", "status": "completed"}],
            ),
        ]

        nodes, _, _ = graph.build_graph(session, events)
        step = next(node for node in nodes if node.kind == "plan_step")

        self.assertEqual(step.status, "done")

    def test_mixed_js_wrapper_emits_plan_and_command(self):
        raw = """
        const p = await tools.update_plan({plan:[
          {step:"Inspect parser",status:"in_progress"},
          {step:"Run tests",status:"pending"}
        ]});
        const r = await tools.exec_command({"cmd":"rg -n parser scripts"});
        text(r.output);
        """

        events = graph.normalize_tool_call_events(
            "exec", raw, call_id="call-1", seq=0, ts="2026-01-01T00:00:00Z"
        )

        self.assertEqual([event.kind for event in events], ["plan_update", "tool_call"])
        self.assertEqual(len(events[0].plan_steps), 2)
        self.assertEqual(events[1].command, "rg -n parser scripts")

    def test_wrapped_patch_variable_keeps_edited_files(self):
        raw = """
        const patch = `*** Begin Patch
        *** Update File: scripts/example.py
        *** End Patch`;
        const result = await tools.apply_patch(patch);
        text(result);
        """

        events = graph.normalize_tool_call_events(
            "exec", raw, call_id="call-2", seq=0, ts="2026-01-01T00:00:00Z"
        )

        self.assertEqual(events[0].tool_family, "patch")
        self.assertEqual(events[0].files, ["scripts/example.py"])

    def test_patch_path_stops_at_escaped_newline(self):
        payload = r"*** Update File: scripts/example.py\n@@\n-old\n+new"

        self.assertEqual(graph.extract_patch_files(payload), ["scripts/example.py"])

    def test_patch_path_ignores_marker_added_as_source_text(self):
        payload = (
            "*** Update File: tests/test_parser.py\n"
            "+payload = r\"*** Update File: scripts/not-really-edited.py\\n@@\"\n"
            "*** End Patch"
        )

        self.assertEqual(graph.extract_patch_files(payload), ["tests/test_parser.py"])

    def test_parse_apply_patch_extracts_ops_and_bodies(self):
        payload = (
            "*** Begin Patch\n"
            "*** Add File: src/new.py\n"
            "+print('hi')\n"
            "*** Update File: src/old.py\n"
            "@@\n"
            "-a\n"
            "+b\n"
            "*** Delete File: src/gone.py\n"
            "*** End Patch\n"
        )
        ops = graph.parse_apply_patch(payload)
        self.assertEqual(
            [(o["op"], o["path"]) for o in ops],
            [
                ("add", "src/new.py"),
                ("update", "src/old.py"),
                ("delete", "src/gone.py"),
            ],
        )
        self.assertIn("+print('hi')", ops[0]["body"])
        self.assertIn("-a", ops[1]["body"])
        self.assertIn("+b", ops[1]["body"])

    def test_parse_apply_patch_unwraps_js_escaped_wrapper(self):
        # Real rollouts often store the patch as a JS string with literal \n.
        payload = (
            'const patch = "*** Begin Patch\\n'
            '*** Update File: scripts/example.py\\n'
            '@@\\n-old\\n+new\\n'
            '*** End Patch";\n'
            "const result = await tools.apply_patch(patch);\n"
        )
        ops = graph.parse_apply_patch(payload)
        self.assertEqual(len(ops), 1)
        self.assertEqual(ops[0]["op"], "update")
        self.assertEqual(ops[0]["path"], "scripts/example.py")
        self.assertIn("-old", ops[0]["body"])
        self.assertIn("+new", ops[0]["body"])

    def test_parse_apply_patch_preserves_source_escape_sequences(self):
        direct = (
            "*** Begin Patch\n"
            "*** Update File: src/example.py\n"
            "@@\n"
            '-value = "old\\n"\n'
            '+value = "new\\n"\n'
            "*** End Patch\n"
        )
        wrapped = direct.replace("\\", "\\\\").replace("\n", "\\n")

        for payload in (direct, f'const patch = "{wrapped}";'):
            with self.subTest(payload=payload[:20]):
                ops = graph.parse_apply_patch(payload)
                self.assertEqual(len(ops), 1)
                self.assertIn('-value = "old\\n"', ops[0]["body"])
                self.assertIn('+value = "new\\n"', ops[0]["body"])

    def test_build_disk_index_from_edit_tool_io(self):
        nodes = [
            graph.GraphNode(
                id="turn_1_edit_1",
                kind="edit",
                title="Edited 2 files",
                status="ok",
                ts_start="2026-01-01T00:00:10Z",
                ts_end="2026-01-01T00:00:12Z",
                files=["a.py", "b.py"],
                tool_io=[
                    {
                        "seq": 5,
                        "call_id": "c1",
                        "family": "patch",
                        "command": "patch a.py, b.py",
                        "input": (
                            "*** Update File: a.py\n@@\n-old\n+new\n"
                            "*** Add File: b.py\n+hello\n"
                        ),
                        "output": "Success",
                        "status": "ok",
                    }
                ],
            )
        ]
        disk = graph.build_disk_index(nodes)
        self.assertEqual(disk["touch_count"], 2)
        self.assertEqual(disk["file_count"], 2)
        self.assertEqual(disk["add_count"], 1)
        self.assertEqual(disk["update_count"], 1)
        paths = {t["path"] for t in disk["touches"]}
        self.assertEqual(paths, {"a.py", "b.py"})
        self.assertTrue(all(t["node_id"] == "turn_1_edit_1" for t in disk["touches"]))
        self.assertTrue(any(t.get("body") and "+new" in t["body"] for t in disk["touches"]))

    def test_build_disk_index_deduplicates_same_call_across_graph_nodes(self):
        entry = {
            "seq": 5,
            "call_id": "c1",
            "family": "patch",
            "command": "patch a.py",
            "input": "*** Update File: a.py\n@@\n-old\n+new\n",
            "output": "Success",
            "status": "ok",
        }
        nodes = [
            graph.GraphNode(
                id=node_id,
                kind=kind,
                title=node_id,
                status="ok",
                ts_start="2026-01-01T00:00:10Z",
                ts_end="2026-01-01T00:00:12Z",
                files=["a.py"],
                tool_io=[entry],
            )
            for node_id, kind in (("turn_1_cluster", "cluster"), ("turn_1_edit_2", "edit"))
        ]

        disk = graph.build_disk_index(nodes)

        self.assertEqual(disk["touch_count"], 1)
        self.assertEqual(disk["update_count"], 1)
        self.assertEqual(len({touch["id"] for touch in disk["touches"]}), 1)

    def test_build_disk_index_keeps_repeated_path_within_one_call(self):
        node = graph.GraphNode(
            id="turn_1_edit_1",
            kind="edit",
            title="Repeated edit",
            status="ok",
            ts_start="2026-01-01T00:00:10Z",
            ts_end="2026-01-01T00:00:12Z",
            files=["a.py"],
            tool_io=[
                {
                    "seq": 5,
                    "call_id": "c1",
                    "family": "patch",
                    "input": (
                        "*** Update File: a.py\n@@\n-old\n+middle\n"
                        "*** Update File: a.py\n@@\n-middle\n+new\n"
                    ),
                    "status": "ok",
                }
            ],
        )

        disk = graph.build_disk_index([node])

        self.assertEqual(disk["touch_count"], 2)
        self.assertEqual(len({touch["id"] for touch in disk["touches"]}), 2)

    def test_exec_envelope_wins_over_exit_code_text_in_stdout(self):
        output = [
            {"type": "input_text", "text": "Script completed\nWall time 0.1 seconds\nOutput:\n"},
            {"type": "input_text", "text": "example source says exit_code = 1\n"},
        ]

        self.assertEqual(graph.result_status({}, output), ("ok", 0))

    def test_plan_step_keeps_work_from_its_active_interval(self):
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        events = [
            graph.Event(
                id="e0", seq=0, ts="2026-01-01T00:00:00Z", kind="plan_update",
                title="start", plan_steps=[{"step": "Implement", "status": "in_progress"}],
            ),
            graph.Event(
                id="e1", seq=1, ts="2026-01-01T00:00:01Z", kind="tool_call",
                title="patch app.py", tool_family="patch", files=["app.py"], status="ok",
            ),
            graph.Event(
                id="e2", seq=2, ts="2026-01-01T00:00:02Z", kind="plan_update",
                title="done", plan_steps=[{"step": "Implement", "status": "completed"}],
            ),
        ]

        nodes, _, _ = graph.build_graph(session, events)
        step = next(node for node in nodes if node.kind == "plan_step")

        self.assertEqual(step.status, "done")
        self.assertEqual(step.tool_calls, 1)
        self.assertEqual(step.files, ["app.py"])
        self.assertTrue(any(node.kind == "edit" for node in nodes))

    def test_aborted_turn_is_not_reported_done(self):
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        events = [
            graph.Event(
                id="e0", seq=0, ts="2026-01-01T00:00:00Z", kind="user_message",
                title="Start", text="Start", status="ok",
            ),
            graph.Event(
                id="e1", seq=1, ts="2026-01-01T00:00:01Z", kind="turn_abort",
                title="turn aborted", status="aborted",
            ),
        ]

        nodes, _, _ = graph.build_graph(session, events)
        turn = next(node for node in nodes if node.kind == "turn")

        self.assertEqual(turn.status, "aborted")

    def test_turn_nodes_carry_codex_turn_id(self):
        """task_started.turn_id is attached to the turn node and its work children."""
        path = self.write_rollout(
            [
                {
                    "timestamp": "2026-01-01T00:00:00Z",
                    "type": "session_meta",
                    "payload": {
                        "id": "session-turn-id",
                        "cwd": "/tmp/project",
                        "thread_source": "user",
                    },
                },
                {
                    "timestamp": "2026-01-01T00:00:01Z",
                    "type": "event_msg",
                    "payload": {
                        "type": "task_started",
                        "turn_id": "019f69a4-92a4-70a1-aa94-e561edd7a40e",
                    },
                },
                {
                    "timestamp": "2026-01-01T00:00:02Z",
                    "type": "event_msg",
                    "payload": {
                        "type": "user_message",
                        "message": "Fix the flaky test",
                    },
                },
                {
                    "timestamp": "2026-01-01T00:00:03Z",
                    "type": "response_item",
                    "payload": {
                        "type": "function_call",
                        "name": "shell_command",
                        "call_id": "c1",
                        "arguments": json.dumps({"command": "pytest tests/"}),
                    },
                },
                {
                    "timestamp": "2026-01-01T00:00:04Z",
                    "type": "response_item",
                    "payload": {
                        "type": "function_call_output",
                        "call_id": "c1",
                        "output": "1 failed",
                    },
                },
            ]
        )
        session, events = graph.parse_rollout(path)
        nodes, spine, _ = graph.build_graph(session, events, highlights=False)
        turn = next(node for node in nodes if node.kind == "turn")
        self.assertEqual(turn.turn_id, "019f69a4-92a4-70a1-aa94-e561edd7a40e")
        work = [n for n in nodes if n.id in turn.children]
        self.assertTrue(work)
        self.assertTrue(all(n.turn_id == turn.turn_id for n in work))

        payload = {
            "session": session.__dict__,
            "spine": spine,
            "nodes": [n.__dict__ for n in nodes],
        }
        turn_json = next(n for n in payload["nodes"] if n["kind"] == "turn")
        self.assertEqual(turn_json["turn_id"], "019f69a4-92a4-70a1-aa94-e561edd7a40e")

    def test_plan_step_inherits_turn_id_from_preceding_task_start(self):
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        turn_id = "019f69a4-92a4-70a1-aa94-e561edd7a40e"
        events = [
            graph.Event(
                id="e0", seq=0, ts="2026-01-01T00:00:00Z", kind="task_start",
                title="task started", turn_id=turn_id, status="active",
            ),
            graph.Event(
                id="e1", seq=1, ts="2026-01-01T00:00:01Z", kind="user_message",
                title="Implement", text="Implement", status="ok",
            ),
            graph.Event(
                id="e2", seq=2, ts="2026-01-01T00:00:02Z", kind="plan_update",
                title="plan", plan_steps=[{"step": "Build", "status": "in_progress"}],
            ),
            graph.Event(
                id="e3", seq=3, ts="2026-01-01T00:00:03Z", kind="tool_call",
                title="patch app.py", tool_family="patch", files=["app.py"], status="ok",
            ),
        ]

        nodes, _, _ = graph.build_graph(session, events)
        step = next(node for node in nodes if node.kind == "plan_step")

        self.assertEqual(step.turn_id, turn_id)
        self.assertTrue(step.children)
        children = [node for node in nodes if node.id in step.children]
        self.assertTrue(all(node.turn_id == turn_id for node in children))

    def test_markdown_export_is_bounded_agent_handoff(self):
        session = graph.SessionRef(
            session_id="session-123",
            rollout_path="/tmp/rollout.jsonl",
            cwd="/tmp/project",
            branch="feature/export",
            title="Fix the exporter",
            started_at="2026-01-01T00:00:00Z",
            updated_at="2026-01-01T00:01:00Z",
        )
        nodes = [
            graph.GraphNode(
                id="goal", kind="goal", title="Fix the exporter", status="done",
                ts_start="2026-01-01T00:00:00Z", ts_end="2026-01-01T00:01:00Z",
                children=["turn_1"],
            ),
            graph.GraphNode(
                id="turn_1", kind="turn", title="Implement Markdown export", status="failed",
                ts_start="2026-01-01T00:00:01Z", ts_end="2026-01-01T00:01:00Z",
                tool_calls=2, files=["scripts/export.py"], children=["turn_1_verify"],
                summary_text="The first verification exposed a formatting bug.",
            ),
            graph.GraphNode(
                id="turn_1_verify", kind="verify", title="Run export tests", status="failed",
                ts_start="2026-01-01T00:00:30Z", ts_end="2026-01-01T00:00:35Z",
                tool_calls=1, sample_commands=["python3 -m unittest"],
                tool_io=[
                    {
                        "command": "python3 -m unittest",
                        "output": "FAILED (failures=1)",
                        "status": "failed",
                    }
                ],
            ),
        ]
        stats = {
            "used_plan_spine": False,
            "highlights": False,
            "normalized_events": 8,
            "tool_calls": 2,
            "ok_tools": 1,
            "failed_tools": 1,
            "user_messages": 1,
            "subagent_count": 0,
            "highlights_omitted": 0,
        }

        markdown = graph.render_markdown(session, nodes, ["goal", "turn_1"], stats)

        self.assertIn("# Codex run handoff", markdown)
        self.assertIn("## Primary goal", markdown)
        self.assertIn("Implement Markdown export", markdown)
        self.assertIn("scripts/export.py", markdown)
        self.assertIn("## Failure evidence", markdown)
        self.assertIn("FAILED (failures=1)", markdown)
        self.assertIn("Hidden reasoning", markdown)
        self.assertIn("## Map topology", markdown)
        self.assertIn("```mermaid", markdown)
        self.assertIn("flowchart TD", markdown)
        # Line breaks in node labels must be Mermaid <br/>, not a literal \n.
        self.assertIn('turn_1["FAIL Turn<br/>1. Implement Markdown export"]:::failed', markdown)


if __name__ == "__main__":
    unittest.main()
