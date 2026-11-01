import json
from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ProtocolTests(unittest.TestCase):
    def exchange(self, requests):
        mcp = json.loads((ROOT / ".mcp.json").read_text())["mcpServers"]["openaccs"]
        run = subprocess.run([mcp["command"], *mcp["args"]], cwd=ROOT / mcp["cwd"],
                             input="".join(json.dumps(r) + "\n" for r in requests), text=True,
                             capture_output=True, timeout=5)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stderr, "")
        return [json.loads(line) for line in run.stdout.splitlines()]

    def test_initialization_discovery_and_notification(self):
        replies = self.exchange([
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}])
        self.assertEqual(len(replies), 2)
        self.assertEqual(replies[0]["result"]["serverInfo"]["name"], "openaccs")
        self.assertEqual(replies[0]["result"]["serverInfo"]["version"], "0.1.2")
        tools = {t["name"] for t in replies[1]["result"]["tools"]}
        self.assertEqual(len(tools), 10)
        self.assertIn("task_resume", tools)

    def test_invalid_task_input_is_error_without_creating_task(self):
        replies = self.exchange([{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "task_prepare", "arguments": {"taskId": "../escape"}}}])
        self.assertTrue(replies[0]["result"]["isError"])

    def test_native_manifest_paths_exist(self):
        manifest = json.loads((ROOT / ".codex-plugin/plugin.json").read_text())
        self.assertTrue(manifest["requires_local_executor"])
        self.assertEqual(manifest["version"], "0.1.2")
        self.assertTrue((ROOT / manifest["mcpServers"]).is_file())
        self.assertTrue((ROOT / manifest["skills"] / "orchestrate/SKILL.md").is_file())
        mcp = json.loads((ROOT / ".mcp.json").read_text())["mcpServers"]["openaccs"]
        self.assertEqual(mcp["cwd"], ".")
        self.assertTrue((ROOT / mcp["args"][0]).is_file())


if __name__ == "__main__": unittest.main()
