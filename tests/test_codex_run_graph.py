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

    def test_session_listing_skips_rollouts_that_cannot_be_stat_ed(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            home = Path(temp_dir)
            sessions = home / ".codex" / "sessions" / "2026" / "01" / "01"
            sessions.mkdir(parents=True)
            missing = sessions / "rollout-missing.jsonl"
            missing.symlink_to(home / "already-archived.jsonl")
            rollout = (
                sessions
                / "rollout-2026-01-01T00-00-00-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl"
            )
            rollout.write_text(
                json.dumps(
                    {
                        "type": "session_meta",
                        "payload": {"id": "session-id", "cwd": "/tmp/project"},
                    }
                ),
                encoding="utf-8",
            )

            stdout = StringIO()
            with patch.object(graph.Path, "home", return_value=home), redirect_stdout(stdout):
                status = graph.main(["--list", "--json"])
                default_rollout = graph.find_default_rollout()

            payload = json.loads(stdout.getvalue())
            self.assertEqual(status, 0)
            self.assertEqual([item["path"] for item in payload["sessions"]], [str(rollout)])
            self.assertEqual(default_rollout, rollout)

    def test_session_listing_reports_latest_task_state_past_title_window(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            home = Path(temp_dir)
            sessions = home / ".codex" / "sessions" / "2026" / "01" / "01"
            sessions.mkdir(parents=True)
            rollout = sessions / "rollout-2026-01-01T00-00-00-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl"
            records = [
                {
                    "type": "session_meta",
                    "payload": {"id": "session-id", "cwd": "/tmp/project"},
                },
                {
                    "type": "event_msg",
                    "payload": {"type": "task_started", "turn_id": "turn-1"},
                },
                {
                    "type": "response_item",
                    "payload": {"type": "message", "content": "x" * 600_000},
                },
            ]
            rollout.write_text(
                "\n".join(json.dumps(record) for record in records), encoding="utf-8"
            )

            stdout = StringIO()
            with patch.object(graph.Path, "home", return_value=home), redirect_stdout(stdout):
                status = graph.main(["--list", "--json"])

            payload = json.loads(stdout.getvalue())
            self.assertEqual(status, 0)
            self.assertTrue(payload["sessions"][0]["in_progress"])

            with rollout.open("a", encoding="utf-8") as fh:
                fh.write(
                    "\n"
                    + json.dumps(
                        {
                            "type": "event_msg",
                            "payload": {"type": "task_complete", "turn_id": "turn-1"},
                        }
                    )
                )
            self.assertFalse(graph.rollout_in_progress(rollout))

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

    def test_yielded_command_uses_final_continuation_result(self):
        path = self.write_rollout(
            [
                {
                    "timestamp": "2026-01-01T00:00:00Z",
                    "type": "event_msg",
                    "payload": {"type": "task_started", "turn_id": "turn-1"},
                },
                {
                    "timestamp": "2026-01-01T00:00:01Z",
                    "type": "event_msg",
                    "payload": {"type": "user_message", "message": "Run the long job"},
                },
                {
                    "timestamp": "2026-01-01T00:00:02Z",
                    "type": "response_item",
                    "payload": {
                        "type": "custom_tool_call",
                        "name": "exec",
                        "call_id": "exec-call",
                        "input": (
                            'const r = await tools.exec_command({"cmd":"long-job"});'
                        ),
                    },
                },
                {
                    "timestamp": "2026-01-01T00:00:03Z",
                    "type": "response_item",
                    "payload": {
                        "type": "custom_tool_call_output",
                        "call_id": "exec-call",
                        "output": "Script running with cell ID 77",
                    },
                },
                {
                    "timestamp": "2026-01-01T00:00:04Z",
                    "type": "response_item",
                    "payload": {
                        "type": "function_call",
                        "name": "wait",
                        "call_id": "wait-call",
                        "arguments": '{"cell_id":"77"}',
                    },
                },
                {
                    "timestamp": "2026-01-01T00:00:05Z",
                    "type": "response_item",
                    "payload": {
                        "type": "function_call_output",
                        "call_id": "wait-call",
                        "output": [
                            {
                                "type": "input_text",
                                "text": "Script completed\n" + ("progress\n" * 1_000),
                            },
                            {"type": "input_text", "text": "session:30812"},
                        ],
                    },
                },
                {
                    "timestamp": "2026-01-01T00:00:06Z",
                    "type": "response_item",
                    "payload": {
                        "type": "function_call",
                        "name": "write_stdin",
                        "call_id": "write-call",
                        "arguments": '{"session_id":30812,"chars":""}',
                    },
                },
                {
                    "timestamp": "2026-01-01T00:00:07Z",
                    "type": "response_item",
                    "payload": {
                        "type": "function_call_output",
                        "call_id": "write-call",
                        "output": "Process exited with code 0\nFinal output",
                    },
                },
            ]
        )

        _, events = graph.parse_rollout(path)
        command = next(
            event
            for event in events
            if event.kind == "tool_call" and event.tool_family == "command"
        )

        self.assertEqual(command.command, "long-job")
        self.assertEqual(command.status, "ok")
        self.assertEqual(command.exit_code, 0)
        self.assertIn("Final output", command.output_text)
        self.assertNotIn("progress", command.output_text)

    def test_live_session_marks_goal_active(self):
        events = [
            graph.Event(
                id="e0",
                seq=0,
                ts="2026-01-01T00:00:00Z",
                kind="user_message",
                title="Build the app",
                text="Build the app",
            )
        ]
        live = graph.SessionRef(
            session_id="session",
            rollout_path="rollout.jsonl",
            in_progress=True,
        )
        complete = graph.SessionRef(
            session_id="session",
            rollout_path="rollout.jsonl",
            in_progress=False,
        )

        live_nodes, _, _ = graph.build_graph(live, events)
        complete_nodes, _, _ = graph.build_graph(complete, events)

        self.assertEqual(live_nodes[0].status, "active")
        self.assertEqual(complete_nodes[0].status, "done")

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

    def test_build_disk_index_counts_items_past_touch_limit(self):
        node = graph.GraphNode(
            id="turn_1_edit_1",
            kind="edit",
            title="Two file patch",
            status="ok",
            ts_start="2026-01-01T00:00:10Z",
            ts_end="2026-01-01T00:00:12Z",
            files=["a.py", "b.py"],
            tool_io=[
                {
                    "seq": 5,
                    "call_id": "c1",
                    "family": "patch",
                    "input": (
                        "*** Update File: a.py\n@@\n-old\n+new\n"
                        "*** Add File: b.py\n+hello\n"
                    ),
                    "status": "ok",
                }
            ],
        )

        with patch.object(graph, "MAX_DISK_TOUCHES", 1):
            disk = graph.build_disk_index([node])

        self.assertEqual(len(disk["touches"]), 1)
        self.assertEqual(disk["touches_overflow"], 1)
        self.assertEqual(disk["touch_count"], 2)
        self.assertEqual(disk["file_count"], 2)
        self.assertEqual(disk["files_overflow"], 1)
        self.assertEqual(disk["add_count"], 1)
        self.assertEqual(disk["update_count"], 1)
        self.assertEqual(disk["delete_count"], 0)

    def test_build_disk_index_keeps_files_after_capped_patch_preview(self):
        patch_text = (
            "*** Begin Patch\n"
            "*** Update File: first.py\n"
            + ("+" + "x" * 100 + "\n") * 65
            + "*** Update File: later.py\n"
            "+new\n"
            "*** End Patch\n"
        )
        event = graph.normalize_tool_call_events(
            "apply_patch",
            patch_text,
            call_id="large-patch",
            seq=5,
            ts="2026-01-01T00:00:10Z",
        )[0]
        self.assertGreater(len(patch_text), 6_000)
        self.assertEqual(event.files, ["first.py", "later.py"])
        self.assertNotIn("*** Update File: later.py", event.input_text)

        node = graph.GraphNode(
            id="turn_1_edit_1",
            kind="edit",
            title="Large patch",
            status="done",
            ts_start=event.ts,
            ts_end=event.ts,
            files=event.files,
            tool_io=[
                {
                    "seq": event.seq,
                    "call_id": event.call_id,
                    "family": event.tool_family,
                    "files": event.files,
                    "input": event.input_text,
                    "status": "ok",
                }
            ],
        )

        disk = graph.build_disk_index([node])

        self.assertEqual(
            {touch["path"] for touch in disk["touches"]},
            {"first.py", "later.py"},
        )

    def test_child_cap_keeps_every_subagent_as_direct_branch(self):
        events = []
        for seq, command in enumerate(
            ["rg alpha", "python -m unittest", "rg beta", "python -m pytest"],
        ):
            events.append(
                graph.Event(
                    id=f"e{seq}",
                    seq=seq,
                    ts=f"2026-01-01T00:00:0{seq}Z",
                    kind="tool_call",
                    title=command,
                    tool_family="command",
                    command=command,
                    status="ok",
                )
            )
        for index, name in enumerate(("parser", "swift_logic", "swift_ui"), start=4):
            events.append(
                graph.Event(
                    id=f"e{index}",
                    seq=index,
                    ts=f"2026-01-01T00:00:0{index}Z",
                    kind="subagent_start",
                    title=f"subagent started: /root/{name}",
                    tool_family="spawn_agent",
                    child_session_id=f"child-{name}",
                    agent_path=f"/root/{name}",
                    status="active",
                )
            )

        direct, nested = graph.compress_window(
            events,
            0,
            len(events),
            "plan_0",
            "plan_0",
        )

        direct_subagents = [node for node in direct if node.kind == "subagent"]
        self.assertEqual(len(direct_subagents), 3)
        self.assertEqual(
            {node.child_session_id for node in direct_subagents},
            {"child-parser", "child-swift_logic", "child-swift_ui"},
        )
        self.assertTrue(any(node.kind == "cluster" for node in direct))
        self.assertFalse(any(node.kind == "subagent" for node in nested))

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

    def test_plan_title_aliases_match_rewritten_wording(self):
        left = "Harden and speed up Better title generation"
        right = "Speed up Better title generation and harden paths"
        self.assertTrue(graph.titles_are_plan_aliases(left, right))
        self.assertGreaterEqual(graph.plan_step_title_similarity(left, right), 0.55)
        self.assertFalse(
            graph.titles_are_plan_aliases(
                "Inventory dirty worktrees",
                "Run full tests and verify builds",
            )
        )

    def test_quoted_plan_keys_decode_from_exec_wrapper(self):
        wrapper = (
            'tools.update_plan({explanation:"done","plan":['
            '{"step":"Implement feature","status":"completed"},'
            '{"step":"Run Python checks","status":"completed"}]})'
        )

        events = graph.normalize_tool_call_events(
            "exec",
            wrapper,
            call_id="plan-call",
            seq=1,
            ts="2026-01-01T00:00:00Z",
        )

        self.assertEqual(len(events), 1)
        self.assertEqual(events[0].kind, "plan_update")
        self.assertEqual(
            events[0].plan_steps,
            [
                {"id": "0", "step": "Implement feature", "status": "completed"},
                {"id": "1", "step": "Run Python checks", "status": "completed"},
            ],
        )

    def test_completed_final_verification_claims_trailing_check_block(self):
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        events = [
            graph.Event(
                id="e0",
                seq=0,
                ts="2026-01-01T00:00:00Z",
                kind="plan_update",
                title="start",
                plan_steps=[
                    {"step": "Audit project", "status": "in_progress"},
                    {"step": "Run Python checks and builds", "status": "pending"},
                ],
            ),
            graph.Event(
                id="e1",
                seq=1,
                ts="2026-01-01T00:00:01Z",
                kind="tool_call",
                title="rg TODO",
                tool_family="command",
                command="rg TODO",
                status="ok",
            ),
            graph.Event(
                id="e2",
                seq=2,
                ts="2026-01-01T00:00:02Z",
                kind="tool_call",
                title="python3 -m unittest",
                tool_family="command",
                command="python3 -m unittest discover -s tests -v",
                status="ok",
            ),
            graph.Event(
                id="e3",
                seq=3,
                ts="2026-01-01T00:00:03Z",
                kind="tool_call",
                title="xcodebuild",
                tool_family="command",
                command="xcodebuild -project App.xcodeproj build",
                status="ok",
            ),
            graph.Event(
                id="e4",
                seq=4,
                ts="2026-01-01T00:00:04Z",
                kind="plan_update",
                title="done",
                plan_steps=[
                    {"step": "Audit project", "status": "completed"},
                    {"step": "Run Python checks and builds", "status": "completed"},
                ],
            ),
        ]

        nodes, _, _ = graph.build_graph(session, events)
        steps = [node for node in nodes if node.kind == "plan_step"]
        self.assertEqual(steps[0].tool_calls, 1)
        self.assertEqual(steps[1].tool_calls, 2)
        self.assertTrue(
            any(
                child.kind == "verify"
                for child in nodes
                if child.id in steps[1].children
            )
        )

    def test_rewritten_plan_titles_still_attach_tools_to_spine_step(self):
        """Later update_plan wording aliases onto the fullest spine snapshot."""
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        events = [
            graph.Event(
                id="e0",
                seq=0,
                ts="2026-01-01T00:00:00Z",
                kind="plan_update",
                title="full plan",
                plan_steps=[
                    {
                        "step": "Harden and speed up Better title generation",
                        "status": "pending",
                    },
                    {
                        "step": "Restrict rollout-driven links and file opening",
                        "status": "pending",
                    },
                    {
                        "step": "Run full tests and verify the worktree state",
                        "status": "pending",
                    },
                ],
            ),
            # Shorter rewrite with different wording — must not replace the spine.
            graph.Event(
                id="e1",
                seq=1,
                ts="2026-01-01T00:00:01Z",
                kind="plan_update",
                title="rewritten titles",
                plan_steps=[
                    {
                        "step": "Speed up Better title generation and harden paths",
                        "status": "in_progress",
                    },
                    {
                        "step": "Run tests and verify the worktree state",
                        "status": "pending",
                    },
                ],
            ),
            graph.Event(
                id="e2",
                seq=2,
                ts="2026-01-01T00:00:02Z",
                kind="tool_call",
                title="patch OpenAITitleEnhancer.swift",
                tool_family="patch",
                files=["OpenAITitleEnhancer.swift"],
                status="ok",
            ),
            graph.Event(
                id="e3",
                seq=3,
                ts="2026-01-01T00:00:03Z",
                kind="plan_update",
                title="title work done",
                plan_steps=[
                    {
                        "step": "Speed up Better title generation and harden paths",
                        "status": "completed",
                    },
                    {
                        "step": "Run tests and verify the worktree state",
                        "status": "in_progress",
                    },
                ],
            ),
            graph.Event(
                id="e4",
                seq=4,
                ts="2026-01-01T00:00:04Z",
                kind="tool_call",
                title="python3 -m unittest",
                tool_family="command",
                command="python3 -m unittest discover -s tests -v",
                status="ok",
            ),
        ]

        nodes, spine, _ = graph.build_graph(session, events)
        steps = [node for node in nodes if node.kind == "plan_step"]
        self.assertEqual(len(steps), 3)
        title_step, link_step, verify_step = steps

        # Spine keeps the original fullest wording.
        self.assertEqual(
            title_step.title,
            "Harden and speed up Better title generation",
        )
        self.assertEqual(title_step.status, "done")
        self.assertEqual(title_step.tool_calls, 1)
        self.assertEqual(title_step.files, ["OpenAITitleEnhancer.swift"])

        # Middle step never became active under any alias.
        self.assertEqual(link_step.tool_calls, 0)

        self.assertEqual(verify_step.status, "active")
        self.assertEqual(verify_step.tool_calls, 1)
        self.assertEqual(spine[1:], [title_step.id, link_step.id, verify_step.id])

    def test_empty_plan_update_does_not_end_active_step_window(self):
        """Zero-step plan_update events are ignored for windows and spine."""
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        events = [
            graph.Event(
                id="e0",
                seq=0,
                ts="2026-01-01T00:00:00Z",
                kind="plan_update",
                title="start",
                plan_steps=[
                    {"step": "Implement feature", "status": "in_progress"},
                    {"step": "Run tests", "status": "pending"},
                ],
            ),
            graph.Event(
                id="e1",
                seq=1,
                ts="2026-01-01T00:00:01Z",
                kind="tool_call",
                title="patch app.py",
                tool_family="patch",
                files=["app.py"],
                status="ok",
            ),
            # Malformed / empty plan payload mid-run must not close the window.
            graph.Event(
                id="e2",
                seq=2,
                ts="2026-01-01T00:00:02Z",
                kind="plan_update",
                title="empty",
                plan_steps=[],
            ),
            graph.Event(
                id="e3",
                seq=3,
                ts="2026-01-01T00:00:03Z",
                kind="tool_call",
                title="patch util.py",
                tool_family="patch",
                files=["util.py"],
                status="ok",
            ),
            graph.Event(
                id="e4",
                seq=4,
                ts="2026-01-01T00:00:04Z",
                kind="plan_update",
                title="done",
                plan_steps=[
                    {"step": "Implement feature", "status": "completed"},
                    {"step": "Run tests", "status": "pending"},
                ],
            ),
        ]

        nodes, _, _ = graph.build_graph(session, events)
        steps = [node for node in nodes if node.kind == "plan_step"]
        self.assertEqual(len(steps), 2)
        implement, tests = steps

        self.assertEqual(implement.status, "done")
        self.assertEqual(implement.tool_calls, 2)
        self.assertEqual(implement.files, ["app.py", "util.py"])
        self.assertEqual(tests.tool_calls, 0)

    def test_unrelated_plan_rewrite_does_not_false_alias(self):
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        events = [
            graph.Event(
                id="e0",
                seq=0,
                ts="2026-01-01T00:00:00Z",
                kind="plan_update",
                title="original",
                plan_steps=[
                    {
                        "step": "Inventory dirty worktrees and branches",
                        "status": "in_progress",
                    },
                    {
                        "step": "Harden Better title generation paths",
                        "status": "pending",
                    },
                    # Final step may absorb trailing work; keep title step non-final.
                    {
                        "step": "Run full tests and verify builds",
                        "status": "pending",
                    },
                ],
            ),
            graph.Event(
                id="e1",
                seq=1,
                ts="2026-01-01T00:00:01Z",
                kind="tool_call",
                title="git status",
                tool_family="command",
                command="git status --short",
                status="ok",
            ),
            graph.Event(
                id="e2",
                seq=2,
                ts="2026-01-01T00:00:02Z",
                kind="plan_update",
                title="new topic",
                plan_steps=[
                    {
                        "step": "Build left-panel session search controls",
                        "status": "in_progress",
                    },
                ],
            ),
            graph.Event(
                id="e3",
                seq=3,
                ts="2026-01-01T00:00:03Z",
                kind="tool_call",
                title="patch RunMapView.swift",
                tool_family="patch",
                files=["RunMapView.swift"],
                status="ok",
            ),
        ]

        nodes, _, _ = graph.build_graph(session, events)
        steps = [node for node in nodes if node.kind == "plan_step"]
        inventory, title_step, verify_step, search_step = steps

        self.assertEqual(inventory.tool_calls, 1)
        self.assertNotIn("RunMapView.swift", inventory.files)
        # Unrelated rewrite must not soft-alias onto the title-hardening station.
        self.assertEqual(title_step.tool_calls, 0)
        self.assertEqual(title_step.files, [])
        # The final step stayed pending, so work from the next plan is not attached.
        self.assertEqual(verify_step.tool_calls, 0)
        self.assertEqual(verify_step.files, [])
        self.assertEqual(inventory.status, "abandoned")
        self.assertEqual(search_step.tool_calls, 1)
        self.assertEqual(search_step.files, ["RunMapView.swift"])

    def test_later_plan_period_keeps_earlier_subagent_and_tools(self):
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        first_plan = [
            {"step": "Audit parser", "status": "in_progress"},
            {"step": "Run parser tests", "status": "pending"},
        ]
        events = [
            graph.Event(
                id="e0", seq=0, ts="2026-01-01T00:00:00Z",
                kind="plan_update", title="first", plan_steps=first_plan,
            ),
            graph.Event(
                id="e1", seq=1, ts="2026-01-01T00:00:01Z",
                kind="tool_call", title="spawn_agent parser_audit",
                tool_family="spawn_agent", status="active",
            ),
            graph.Event(
                id="e2", seq=2, ts="2026-01-01T00:00:02Z",
                kind="plan_update", title="first done",
                plan_steps=[
                    {"step": "Audit parser", "status": "completed"},
                    {"step": "Run parser tests", "status": "pending"},
                ],
            ),
            graph.Event(
                id="e3", seq=3, ts="2026-01-01T00:00:03Z",
                kind="plan_update", title="second",
                plan_steps=[
                    {"step": "Watch live sessions", "status": "in_progress"},
                    {"step": "Build the macOS app", "status": "pending"},
                ],
            ),
            graph.Event(
                id="e4", seq=4, ts="2026-01-01T00:00:04Z",
                kind="tool_call", title="patch AppModel.swift",
                tool_family="patch", files=["AppModel.swift"], status="ok",
            ),
        ]

        nodes, _, stats = graph.build_graph(session, events)
        steps = [node for node in nodes if node.kind == "plan_step"]
        subagents = [node for node in nodes if node.kind == "subagent"]

        self.assertEqual([node.title for node in steps], [
            "Audit parser", "Run parser tests", "Watch live sessions", "Build the macOS app"
        ])
        self.assertEqual(len(subagents), 1)
        self.assertIn(subagents[0].id, steps[0].children)
        self.assertEqual(steps[2].files, ["AppModel.swift"])
        self.assertEqual(stats["subagent_count"], 1)

    def test_highlights_remove_omitted_turns_from_nodes_and_stats(self):
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        events = [
            graph.Event(
                id="e0", seq=0, ts="2026-01-01T00:00:00Z", kind="user_message",
                title="Question", text="Question", status="ok",
            ),
            graph.Event(
                id="e1", seq=1, ts="2026-01-01T00:00:01Z", kind="agent_message",
                title="Answer", text="Answer", status="ok",
            ),
            graph.Event(
                id="e2", seq=2, ts="2026-01-01T00:00:02Z", kind="user_message",
                title="Run checks", text="Run checks", status="ok",
            ),
            graph.Event(
                id="e3", seq=3, ts="2026-01-01T00:00:03Z", kind="tool_call",
                title="python3 -m unittest", tool_family="command",
                command="python3 -m unittest", status="ok",
            ),
        ]

        nodes, spine, stats = graph.build_graph(session, events, highlights=True)

        turns = [node for node in nodes if node.kind == "turn"]
        self.assertEqual([node.title for node in turns], ["Run checks"])
        self.assertEqual(spine, ["goal", turns[0].id])
        self.assertEqual(stats["turn_count"], 1)
        self.assertEqual(stats["turn_count_full"], 2)
        self.assertEqual(stats["highlights_omitted"], 1)
        goal = next(node for node in nodes if node.kind == "goal")
        self.assertEqual(goal.children, [turns[0].id])

    def test_empty_tool_output_is_unknown_without_explicit_success(self):
        self.assertEqual(graph.result_status({}, ""), ("unknown", None))
        self.assertEqual(
            graph.result_status({"status": "completed"}, ""),
            ("ok", 0),
        )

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
                        "turn_id": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb",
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
        self.assertEqual(turn.turn_id, "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")
        work = [n for n in nodes if n.id in turn.children]
        self.assertTrue(work)
        self.assertTrue(all(n.turn_id == turn.turn_id for n in work))

        payload = {
            "session": session.__dict__,
            "spine": spine,
            "nodes": [n.__dict__ for n in nodes],
        }
        turn_json = next(n for n in payload["nodes"] if n["kind"] == "turn")
        self.assertEqual(turn_json["turn_id"], "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")

    def test_plan_step_inherits_turn_id_from_preceding_task_start(self):
        session = graph.SessionRef(session_id="session", rollout_path="rollout.jsonl")
        turn_id = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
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
        self.assertIn('goal(["COMP Goal<br/>Fix the exporter"])', markdown)
        self.assertIn("goal --> turn_1", markdown)
        # Line breaks in node labels must be Mermaid <br/>, not a literal \n.
        self.assertIn('turn_1["FAIL Turn<br/>1. Implement Markdown export"]:::failed', markdown)


if __name__ == "__main__":
    unittest.main()
