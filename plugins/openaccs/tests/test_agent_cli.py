import importlib.util
import io
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from agent_cli import parser, dispatch, main


class AgentCLITests(unittest.TestCase):
    def test_default_account_is_selected_without_changing_requested_model_or_effort(self):
        engine = Mock()
        args = parser().parse_args(["run", "--task", "review", "--model", "claude-opus-5-5", "--effort", "high", "--revision", "abc123", "--worktree", "/tmp"])
        with patch("sys.stdin", io.StringIO("Review this change.")):
            dispatch(args, engine)
        sent = engine.run.call_args.args[0]
        self.assertEqual(sent["accountId"], "selected")
        self.assertEqual(sent["model"], "claude-opus-5-5")
        self.assertEqual(sent["effort"], "high")
        self.assertEqual(sent["speed"], "standard")
        self.assertEqual(sent["timeoutSeconds"], 0)
        self.assertEqual(sent["maxTurns"], 0)

    def test_optional_limits_are_explicit_and_can_exceed_old_caps(self):
        engine = Mock()
        args = parser().parse_args(["run", "--task", "review", "--model", "claude-opus-5-5",
                                   "--revision", "abc123", "--worktree", "/tmp",
                                   "--timeout", "3600", "--max-turns", "100"])
        with patch("sys.stdin", io.StringIO("Complete this review.")):
            dispatch(args, engine)
        sent = engine.run.call_args.args[0]
        self.assertEqual(sent["timeoutSeconds"], 3600)
        self.assertEqual(sent["maxTurns"], 100)

    def test_auto_selection_is_explicit(self):
        engine = Mock()
        args = parser().parse_args(["run", "--account", "auto", "--task", "review", "--model", "gpt-6-astra", "--revision", "abc123", "--worktree", "/tmp"])
        with patch("sys.stdin", io.StringIO("Review this change.")):
            dispatch(args, engine)
        self.assertEqual(engine.run.call_args.args[0]["accountId"], "auto")

    def test_selection_preview_never_reads_prompt_or_runs_task(self):
        engine = Mock()
        args = parser().parse_args(["select", "--model", "claude-opus-5-5"])
        with patch("sys.stdin", Mock(read=Mock(side_effect=AssertionError("No prompt needed")))):
            dispatch(args, engine)
        engine.select.assert_called_once_with("claude-opus-5-5", effort="max", account_id="auto")
        engine.run.assert_not_called()

    def test_account_id_and_stdin_passed_without_shell_interpolation(self):
        engine = Mock()
        args = parser().parse_args(["run", "--account", "exact-account", "--task", "review", "--model", "claude-fable-5-1", "--revision", "abc123", "--worktree", "/tmp"])
        with patch("sys.stdin", io.StringIO("Review literal $(nothing) and `nothing`.")):
            dispatch(args, engine)
        sent = engine.run.call_args.args[0]
        self.assertEqual(sent["accountId"], "exact-account")
        self.assertEqual(sent["prompt"], "Review literal $(nothing) and `nothing`.")
        self.assertEqual(sent["mode"], "read")
        self.assertEqual(sent["speed"], "standard")

    def test_result_never_reexecutes(self):
        engine = Mock()
        dispatch(parser().parse_args(["result", "existing"]), engine)
        engine.result.assert_called_once_with("existing")
        engine.run.assert_not_called()

    def test_login_plan_does_not_execute(self):
        engine = Mock()
        dispatch(parser().parse_args(["login-plan", "account"]), engine)
        engine.login_plan.assert_called_once_with("account")
        engine.run.assert_not_called()

    def test_unfinished_runs_have_nonzero_exit(self):
        for state in ("stop_required", "interrupted", "running", "preflight"):
            with patch("sys.argv", ["openaccs-agent", "result", "existing"]), \
                 patch("agent_cli.CLIEngine"), \
                 patch("agent_cli.dispatch", return_value={"state": state}), \
                 patch("sys.stdout", io.StringIO()):
                self.assertNotEqual(main(), 0, state)


if __name__ == "__main__":
    unittest.main()
