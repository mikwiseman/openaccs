import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).parents[1] / "scripts"
sys.path.insert(0, str(SCRIPTS))
import codex_cli


def auth_file(path, account="workspace", user="user", key=None):
    claims = {"email": "test@example.com", "https://api.openai.com/auth": {
        "chatgpt_account_id": account, "chatgpt_user_id": user, "chatgpt_plan_type": "pro"}}
    payload = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"auth_mode": "chatgpt", "OPENAI_API_KEY": key,
                               "tokens": {"id_token": "x." + payload + ".x", "account_id": account}}))
    path.chmod(0o600)


def row():
    return {"id": "row", "provider": "codex", "label": "Test", "codex": {
        "userId": "user", "accountId": "workspace", "email": "test@example.com"}}


class CodexTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name).resolve()
        self.adapter = codex_cli.CodexAdapter(home=self.home, executable="/test/codex")
        self.saved = row()
        p = self.home / "Library/Application Support/OpenAccs/accounts.json"
        p.parent.mkdir(parents=True)
        p.write_text(json.dumps([self.saved]))
        auth_file(self.home / ".codex/auth.json")

    def tearDown(self):
        self.tmp.cleanup()

    def test_default_and_profile_discovery_use_exact_user_and_workspace(self):
        self.assertEqual(self.adapter.config_dir(self.saved), self.home / ".codex")
        self.saved["codex"]["userId"] = "wrong"
        self.assertIsNone(self.adapter.config_dir(self.saved))

    def test_api_key_and_mixed_claims_are_rejected(self):
        p = self.home / ".codex/auth.json"
        auth_file(p, key="fixture-only")
        self.assertIsNone(self.adapter.config_dir(self.saved))
        auth_file(p)
        d = json.loads(p.read_text()); d["tokens"]["account_id"] = "other"; p.write_text(json.dumps(d))
        self.assertIsNone(self.adapter.config_dir(self.saved))

    def test_credential_symlink_not_followed(self):
        p = self.home / ".codex/auth.json"
        p.rename(p.with_suffix(".save")); p.symlink_to(p.with_suffix(".save"))
        self.assertIsNone(self.adapter.config_dir(self.saved))

    def test_clean_env_does_not_reuse_global_codex_home(self):
        with patch.dict(os.environ, {"CODEX_HOME": "/wrong", "CODEX_SQLITE_HOME": "/wrong", "CLAUDE_CONFIG_DIR": "/wrong"}):
            env = self.adapter.environment(self.home / ".codex")
        self.assertEqual(env["CODEX_HOME"], str(self.home / ".codex"))
        self.assertNotIn("CODEX_SQLITE_HOME", env)
        self.assertNotIn("CLAUDE_CONFIG_DIR", env)

    def test_api_and_proxy_environment_are_rejected(self):
        for name in ("OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL"):
            with patch.dict(os.environ, {name: "fixture-only"}):
                with self.assertRaises(codex_cli.TaskError):
                    self.adapter.environment(self.home / ".codex")

    def test_backend_identity_and_ordinary_usage_gate(self):
        a = {"account": {"type": "chatgpt", "email": "test@example.com"},
             "workspaceRouting": {"chatgptAccountId": "workspace", "backendOrigin": "https://chatgpt.com"}}
        u = {"accountId": "workspace", "ordinaryUsageAllowed": True, "rateLimits": {
            "primary": {"usedPercent": 20, "windowDurationMins": 10080, "resetsAt": 2000}}}
        identity, windows = codex_cli.verify_probe(self.saved, a, u)
        self.assertEqual(identity["accountId"], "workspace")
        self.assertEqual(windows[0]["leftPercent"], 80)
        for field, value in (("accountId", "other"), ("ordinaryUsageAllowed", None), ("ordinaryUsageAllowed", False)):
            with self.assertRaises(codex_cli.TaskError):
                codex_cli.verify_probe(self.saved, a, dict(u, **{field: value}))

    def test_invalid_quota_and_account_restrictions_block(self):
        a = {"account": {"type": "chatgpt", "email": "test@example.com"}, "workspaceRouting": {"chatgptAccountId": "workspace"}}
        base = {"accountId": "workspace", "ordinaryUsageAllowed": True}
        for usage in ({}, {"primary": {"usedPercent": 101}}, {"primary": {"usedPercent": True}},
                      {"primary": {"usedPercent": 10}, "spendControlReached": True}):
            with self.assertRaises(codex_cli.TaskError): codex_cli.verify_probe(self.saved, a, dict(base, rateLimits=usage))

    def test_exhausted_windows_keep_their_model_scope(self):
        from account_selection import quota_blockers
        a = {"account": {"type": "chatgpt", "email": "test@example.com"}, "workspaceRouting": {"chatgptAccountId": "workspace"}}
        global_limit = {"primary": {"usedPercent": 10, "windowDurationMins": 10080}}
        model_limit = {"primary": {"usedPercent": 100, "windowDurationMins": 300}}
        u = {"accountId": "workspace", "ordinaryUsageAllowed": True, "rateLimits": global_limit,
             "rateLimitsByLimitId": {"codex": global_limit, "gpt-6-astra": model_limit}}
        _, windows = codex_cli.verify_probe(self.saved, a, u)
        observed = dict(self.saved, windows=windows, asOf=1000)
        self.assertEqual(windows[-1]["limitId"], "gpt-6-astra")
        self.assertEqual(quota_blockers(observed, "gpt-6-astra", now=1000), ["quota_exhausted"])
        self.assertEqual(quota_blockers(observed, "gpt-6-luna", now=1000), [])
        global_limit["primary"]["usedPercent"] = 100
        _, windows = codex_cli.verify_probe(self.saved, a, u)
        self.assertEqual(quota_blockers(dict(observed, windows=windows), "gpt-6-luna", now=1000), ["quota_exhausted"])

    def test_weekly_only_native_proof_has_known_quota_and_ranks_first(self):
        from account_selection import select_account
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 30,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        session = self.adapter.open(self.saved, args)
        account = {"account": {"type": "chatgpt", "email": "test@example.com", "planType": "promax"},
                   "workspaceRouting": {"chatgptAccountId": "workspace"}}
        usage = {"accountId": "workspace", "ordinaryUsageAllowed": True, "rateLimits": {
            "primary": {"usedPercent": 25, "windowDurationMins": 10080}}}
        catalog = [{"model": "gpt-6-astra", "efforts": ["max"]}]
        with patch.object(session, "start"), patch.object(session, "verify_config"), \
             patch.object(session, "catalog", return_value=catalog), \
             patch.object(session, "call", side_effect=[{"config": {"sandbox_mode": "read-only"}}, account, usage]):
            proof = session.preflight(self.saved)
        self.assertEqual(proof["quota"]["status"], "known")
        self.assertEqual(proof["quota"]["source"], "native_codex")
        self.assertEqual(proof["quota"]["fiveHourLimit"], "absent")
        self.assertLess(abs(time.time() - codex_cli.datetime.fromisoformat(proof["quota"]["observedAt"]).timestamp()), 5)
        self.assertEqual(proof["identity"]["plan"], "promax")
        weekly_only = dict(self.saved, **proof, cliReady=True)
        with_five_hour = dict(weekly_only, id="other", windows=[
            {"kind": "fiveHour", "leftPercent": 100, "limitId": "codex"},
            {"kind": "weekly", "leftPercent": 100, "limitId": "codex"}],
            quota=dict(proof["quota"], fiveHourLimit="present"))
        chosen = select_account([with_five_hour, weekly_only], provider="codex", model="gpt-6-astra", effort="max")
        self.assertEqual(chosen["accountId"], self.saved["id"])

    def test_model_only_weekly_bucket_never_claims_no_global_five_hour_cap(self):
        a = {"account": {"type": "chatgpt", "email": "test@example.com"}, "workspaceRouting": {"chatgptAccountId": "workspace"}}
        u = {"accountId": "workspace", "ordinaryUsageAllowed": True, "rateLimits": {
            "limitId": "gpt-6-astra", "primary": {"usedPercent": 20, "windowDurationMins": 10080}}}
        _, windows = codex_cli.verify_probe(self.saved, a, u)
        self.assertEqual(windows[0]["limitId"], "gpt-6-astra")
        metadata = codex_cli.quota_metadata(windows)
        self.assertEqual(metadata["fiveHourLimit"], "unknown")

    def test_exec_command_enforces_account_model_speed_sandbox_and_no_bypass(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 30,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        session = self.adapter.open(self.saved, args)
        cmd = session.command()
        self.assertIn("app-server", cmd)
        self.assertIn('sandbox_mode="read-only"', cmd)
        self.assertIn('forced_chatgpt_workspace_id="workspace"', cmd)
        self.assertIn('service_tier="default"', cmd)
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", cmd)
        self.assertIn("--stdio", cmd)
        self.assertIn('features.hooks=false', cmd)

    def test_result_requires_completed_native_turn_and_session(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 30,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        session = self.adapter.open(self.saved, args)
        session.proof = {"settings": {"sandbox": "read-only"}, "modelAvailable": True}
        started = {"thread": {"id": "s"}, "model": "gpt-6-astra", "modelProvider": "openai",
                   "reasoningEffort": "max", "serviceTier": None, "approvalPolicy": "never",
                   "cwd": str(self.home), "sandbox": {"type": "readOnly", "networkAccess": False}}
        events = [{"method": "item/completed", "params": {"threadId": "wrong", "turnId": "t", "item": {"type": "agentMessage", "text": "wrong"}}},
                  {"method": "item/completed", "params": {"threadId": "s", "turnId": "t", "item": {"type": "agentMessage", "text": "done"}}},
                  {"method": "turn/completed", "params": {"threadId": "s", "turn": {"id": "t", "status": "completed"}}}]
        with patch.object(session, "call", side_effect=[started, {"turn": {"id": "t"}}]), patch.object(session, "next_event", side_effect=events):
            result = session.execute("Test")
        self.assertEqual(result["sessionId"], "s")
        self.assertEqual(result["text"], "done")
        self.assertTrue(result["nativeCompletionVerified"])
        self.assertIsNone(result['nativeServiceTier'])
        self.assertEqual(result['serviceTier'], 'default')
        with patch.object(session, "call", return_value=dict(started, serviceTier="priority")) as call:
            with self.assertRaises(codex_cli.TaskError): session.execute("Test")
            self.assertEqual(call.call_count, 1)  # No prompt dispatched after settings mismatch.

    def test_failed_turn_preserves_sanitized_provider_error(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 30,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        session = self.adapter.open(self.saved, args); session.proof = {"settings": {"sandbox": "read-only"}, "modelAvailable": True}
        started = {"thread": {"id": "s"}, "model": "gpt-6-astra", "modelProvider": "openai",
                   "reasoningEffort": "max", "serviceTier": None, "approvalPolicy": "never",
                   "cwd": str(self.home), "sandbox": {"type": "readOnly", "networkAccess": False}}
        error = {"message": "HTTP 401: Bearer private-fixture-token access_token=private-refresh-fixture sk-fixturesecretvalue",
                 "codexErrorInfo": {"httpConnectionFailed": {"httpStatusCode": 401}},
                 "additionalDetails": "unfiltered body must not be persisted"}
        event = {"method": "turn/completed", "params": {"threadId": "s", "turn": {"id": "t", "status": "failed", "error": error}}}
        with patch.object(session, "call", side_effect=[started, {"turn": {"id": "t"}}]), patch.object(session, "next_event", return_value=event):
            result = session.execute("Test")
        self.assertTrue(result['isError'])
        self.assertFalse(result['nativeCompletionVerified'])
        self.assertEqual(result['error']['code'], 'httpConnectionFailed')
        self.assertEqual(result['error']['httpStatusCode'], 401)
        self.assertIn('HTTP 401', result['error']['message'])
        self.assertIn('HTTP 401', result['text'])
        for secret in ('private-fixture-token', 'private-refresh-fixture', 'sk-fixturesecretvalue', 'unfiltered body'):
            self.assertNotIn(secret, json.dumps(result))

    def test_native_config_checks_disabled_connectors_and_speed(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 30,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        session = self.adapter.open(self.saved, args)
        config = {"model": "gpt-6-astra", "model_reasoning_effort": "max", "service_tier": "default",
                  "model_provider": "openai", "forced_login_method": "chatgpt", "forced_chatgpt_workspace_id": "workspace",
                  "cli_auth_credentials_store": "file", "approval_policy": "never", "sandbox_mode": "read-only",
                  "chatgpt_base_url": "https://chatgpt.com/backend-api/", "apps": {"_default": {"enabled": False}},
                  "sandbox_workspace_write": {"network_access": False},
                  "features": {key: False for key in ('hooks', 'fast_mode', 'ultrafast_mode', 'multi_agent', 'remote_plugin', 'tool_suggest')}}
        session.verify_config(config)
        for key, value in (("service_tier", "priority"), ("mcp_servers", {"anything": {"enabled": True}}),
                           ("plugins", {"anything": {}}), ("apps", {"_default": {"enabled": False}, "named": {"enabled": True}}),
                           ("sandbox_workspace_write", {"network_access": True}), ("model_providers", {"openai": {"env_key": "secret"}})):
            with self.assertRaises(codex_cli.TaskError): session.verify_config(dict(config, **{key: value}))

    def test_metadata_change_prevents_dispatch(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 30,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        session = self.adapter.open(self.saved, args); session.proof = {"settings": {"sandbox": "read-only"}, "modelAvailable": True}
        auth_file(self.home / ".codex/auth.json", account="other")
        with patch.object(session, "call") as call:
            with self.assertRaises(codex_cli.TaskError): session.execute("Test")
            call.assert_not_called()

    def test_notifications_before_rpc_response_are_preserved(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 30,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        session = self.adapter.open(self.saved, args)
        event = {"method": "turn/completed", "params": {"threadId": "s", "turn": {"id": "t", "status": "completed"}}}
        with patch.object(session, "send"), patch.object(session, "read_wire", side_effect=[event, {"id": 1, "result": {"turn": {"id": "t"}}}]):
            response = session.call("turn/start", {})
        self.assertEqual(response["turn"]["id"], "t")
        self.assertEqual(session.next_event(), event)

    def test_catalog_has_explicit_efforts_and_missing_model_blocks_prompt(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 30,
                "model": "gpt-6-luna", "effort": "high", "speed": "standard"}
        session = self.adapter.open(self.saved, args)
        page = {'data': [{'model': 'gpt-6-luna', 'supportedReasoningEfforts': [{'reasoningEffort': 'high'}]},
                         {'model': 'reserve', 'hidden': True, 'supportedReasoningEfforts': [{'reasoningEffort': 'max'}]}], 'nextCursor': None}
        with patch.object(session, 'call', return_value=page):
            catalog = session.catalog()
        self.assertEqual([m['model'] for m in catalog], ['gpt-6-luna'])
        self.assertEqual(catalog[0]['efforts'], ['high'])
        self.assertIn('model="gpt-6-luna"', session.command())
        self.assertIn('model_reasoning_effort="high"', session.command())
        session.proof = {'modelAvailable': False, 'settings': {'sandbox': 'read-only'}}
        with patch.object(session, 'call') as call:
            with self.assertRaises(codex_cli.TaskError): session.execute('Test')
            call.assert_not_called()

    def test_account_listing_does_not_select_a_model(self):
        proof = {'identity': {}, 'windows': [], 'models': [{'model': 'gpt-6-luna', 'efforts': ['high']}],
                 'modelAvailable': False, 'settings': {'model': 'gpt-6-astra', 'effort': 'max', 'speed': 'standard'}}
        with patch.object(codex_cli.CodexSession, 'preflight', return_value=proof):
            item = self.adapter.accounts(True)[0]
        self.assertTrue(item['cliReady'])
        self.assertTrue(item['requiresModelSelection'])
        self.assertEqual(item['blockedBy'], [])
        self.assertNotIn('model', item['settings'])
        self.assertNotIn('modelAvailable', item)

    def test_close_reaps_owned_process_and_deadline_fails(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 30,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        session = self.adapter.open(self.saved, args)
        session.process = subprocess.Popen([sys.executable, "-c", "import time;time.sleep(60)"],
                                           stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True)
        process = session.process
        session.deadline = 0
        with self.assertRaises(codex_cli.TaskError): session.read_wire()
        self.assertTrue(session.close())
        self.assertIsNotNone(process.poll())

    def test_unlimited_execution_still_bounds_native_setup(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 0,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        with patch.object(codex_cli.time, 'monotonic', return_value=100):
            session = self.adapter.open(self.saved, args)
        self.assertEqual(session.deadline, 160)

    def test_long_explicit_limit_cannot_extend_setup_or_send_a_prompt(self):
        from cli_runtime import CLISetupTimeout
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 86400,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        with patch.object(codex_cli.time, 'monotonic', return_value=100):
            session = self.adapter.open(self.saved, args)
        self.assertEqual(session.deadline, 160)
        self.assertEqual(session.execution_deadline, 86500)
        session.proof = {"settings": {"sandbox": "read-only"}, "modelAvailable": True}
        with patch.object(codex_cli.time, 'monotonic', return_value=161), \
             patch.object(session, 'send') as sent:
            with self.assertRaisesRegex(CLISetupTimeout, 'setup timed out'):
                session.execute('This prompt must never reach turn/start')
        self.assertEqual([call.args[0]['method'] for call in sent.call_args_list], ['thread/start'])

    def test_unlimited_turn_finishes_after_old_deadline_and_reaps_process(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 0,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        with patch.object(codex_cli.time, 'monotonic', return_value=100):
            session = self.adapter.open(self.saved, args)
        session.proof = {"settings": {"sandbox": "read-only"}, "modelAvailable": True}
        started = {"thread": {"id": "s"}, "model": "gpt-6-astra", "modelProvider": "openai",
                   "reasoningEffort": "max", "serviceTier": None, "approvalPolicy": "never",
                   "cwd": str(self.home), "sandbox": {"type": "readOnly", "networkAccess": False}}
        events = [
            {"method": "item/completed", "params": {"threadId": "s", "turnId": "t", "item": {"type": "agentMessage", "text": "finished naturally"}}},
            {"method": "turn/completed", "params": {"threadId": "s", "turn": {"id": "t", "status": "completed"}}},
        ]
        session.stderr = tempfile.TemporaryFile()
        session.process = subprocess.Popen([sys.executable, '-c',
            'import sys,time;time.sleep(.02);sys.stdout.write(sys.argv[1]);sys.stdout.flush()',
            ''.join(json.dumps(event)+'\n' for event in events)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=session.stderr, start_new_session=True)
        process = session.process
        session.selector = codex_cli.selectors.DefaultSelector()
        session.selector.register(process.stdout, codex_cli.selectors.EVENT_READ)
        try:
            with patch.object(codex_cli.time, 'monotonic', return_value=1000), \
                 patch.object(session, 'call', side_effect=[started, {"turn": {"id": "t"}}]), \
                 patch.object(session.selector, 'select', wraps=session.selector.select) as selected:
                result = session.execute('Finish the task')
            self.assertIsNone(session.deadline)
            self.assertTrue(result['nativeCompletionVerified'])
            self.assertEqual(result['text'], 'finished naturally')
            self.assertTrue(selected.called)
            self.assertTrue(all(call.args == (.2,) for call in selected.call_args_list))
        finally:
            self.assertTrue(session.close())
        self.assertIsNotNone(process.poll())

    def test_explicit_deadline_is_not_removed_at_dispatch(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 600,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        with patch.object(codex_cli.time, 'monotonic', return_value=100):
            session = self.adapter.open(self.saved, args)
        session.proof = {"settings": {"sandbox": "read-only"}, "modelAvailable": True}
        with patch.object(session, 'call', side_effect=codex_cli.TaskError('fixture stops before prompt')):
            with self.assertRaises(codex_cli.TaskError): session.execute('Test')
        self.assertEqual(session.deadline, 160)
        self.assertEqual(session.execution_deadline, 700)

    def test_unlimited_execution_can_still_be_cancelled(self):
        args = {"mode": "read", "worktree": str(self.home), "timeoutSeconds": 0,
                "model": "gpt-6-astra", "effort": "max", "speed": "standard"}
        session = self.adapter.open(self.saved, args)
        session.deadline = None
        session.process = subprocess.Popen([sys.executable, '-c', 'import time;time.sleep(60)'],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True)
        process = session.process
        self.assertTrue(session.close())
        self.assertIsNotNone(process.poll())


if __name__ == "__main__": unittest.main()
