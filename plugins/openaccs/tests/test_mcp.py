import json
from pathlib import Path
import select
import subprocess
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from mcp_server import call, TOOLS
from runtime import TaskError


class ProtocolTests(unittest.TestCase):
    def test_run_limits_are_optional_and_have_no_fixed_maximum(self):
        request = {"taskId": "review", "worktree": "/tmp/review", "sourceRevision": "abc123", "prompt": "Review only.",
                   "mode": "read", "model": "claude-opus-5-5", "effort": "high", "speed": "standard"}
        for limits in ({}, {"timeoutSeconds": 0, "maxTurns": 0}, {"timeoutSeconds": 3600, "maxTurns": 100},
                       {"timeoutSeconds": 2_000_000_000, "maxTurns": 2_000_000_000}):
            with self.subTest(limits=limits), patch("cli_runtime.CLIEngine") as engine:
                call("cli_run", dict(request, **limits), object())
                self.assertEqual(engine.return_value.run.call_args.args[0], dict(request, **limits))
        spec = next(tool["inputSchema"] for tool in TOOLS if tool["name"] == "cli_run")
        for key in ("timeoutSeconds", "maxTurns"):
            self.assertNotIn(key, spec["required"])
            self.assertEqual(spec["properties"][key]["default"], 0)
            self.assertNotIn("maximum", spec["properties"][key])
            for value in (-1, True):
                with self.subTest(key=key, value=value), patch("cli_runtime.CLIEngine") as engine:
                    with self.assertRaises(TaskError): call("cli_run", dict(request, **{key: value}), object())
                    engine.assert_not_called()

    def test_cli_run_accepts_selected_default_and_auto_without_changing_model(self):
        request = {"taskId": "review", "worktree": "/tmp/review", "sourceRevision": "abc123", "prompt": "Review only.",
                   "mode": "read", "model": "claude-opus-5-5", "effort": "high", "speed": "standard",
                   "timeoutSeconds": 60, "maxTurns": 2}
        for account in (None, "selected", "auto", "exact-account-id"):
            args = dict(request)
            if account is not None:
                args["accountId"] = account
            with patch("cli_runtime.CLIEngine") as engine:
                call("cli_run", args, object())
                sent = engine.return_value.run.call_args.args[0]
                self.assertEqual(sent.get("accountId", "selected"), account or "selected")
                self.assertEqual(sent["model"], "claude-opus-5-5")
                self.assertEqual(sent["effort"], "high")

    def exchange(self, requests):
        mcp = json.loads((ROOT / ".mcp.json").read_text())["mcpServers"]["openaccs"]
        with subprocess.Popen([mcp["command"], *mcp["args"]], cwd=ROOT / mcp["cwd"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as run:
            replies = []
            for request in requests:
                run.stdin.write(json.dumps(request)+"\n"); run.stdin.flush()
                if 'id' in request:
                    self.assertTrue(select.select([run.stdout], [], [], 5)[0], 'MCP reply did not arrive')
                    replies.append(json.loads(run.stdout.readline()))
            run.stdin.close()
            self.assertEqual(run.wait(timeout=5), 0)
            self.assertEqual(run.stderr.read(), "")
            return replies

    def test_initialization_discovery_and_notification(self):
        replies = self.exchange([
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}])
        self.assertEqual(len(replies), 2)
        self.assertEqual(replies[0]["result"]["serverInfo"]["name"], "openaccs")
        self.assertEqual(replies[0]["result"]["serverInfo"]["version"], "0.2.1")
        tools = {t["name"] for t in replies[1]["result"]["tools"]}
        self.assertEqual(len(tools), 14)
        self.assertIn("task_resume", tools)
        self.assertIn("cli_run", tools)
        self.assertIn("cli_accounts", tools)

    def test_invalid_task_input_is_error_without_creating_task(self):
        replies = self.exchange([{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "task_prepare", "arguments": {"taskId": "../escape"}}}])
        self.assertTrue(replies[0]["result"]["isError"])

    def test_desktop_mutation_cannot_change_cli_run(self):
        replies = self.exchange([{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {
            "name": "task_cancel", "arguments": {"taskId": "cli-existing", "expectedAttempt": 1}}}])
        self.assertTrue(replies[0]["result"]["isError"])
        self.assertIn("CLI", replies[0]["result"]["content"][0]["text"])

    def test_native_manifest_paths_exist(self):
        manifest = json.loads((ROOT / ".codex-plugin/plugin.json").read_text())
        self.assertTrue(manifest["requires_local_executor"])
        self.assertEqual(manifest["version"], "0.2.1")
        self.assertTrue((ROOT / manifest["mcpServers"]).is_file())
        self.assertTrue((ROOT / manifest["skills"] / "orchestrate/SKILL.md").is_file())
        mcp = json.loads((ROOT / ".mcp.json").read_text())["mcpServers"]["openaccs"]
        self.assertEqual(mcp["cwd"], ".")
        self.assertTrue((ROOT / mcp["args"][0]).is_file())


if __name__ == "__main__": unittest.main()
