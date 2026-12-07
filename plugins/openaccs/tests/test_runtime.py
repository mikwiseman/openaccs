import copy
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest


SPEC = importlib.util.spec_from_file_location("runtime", Path(__file__).parents[1] / "scripts" / "runtime.py")
runtime = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runtime)


def account(now=1000):
    return {"id": "row-1", "provider": "claude", "label": "Personal", "asOf": now,
            "needsSignIn": False, "pid": 123, "windowIDs": [456],
            "membership": {"accountUuid": "acct", "organizationUuid": "org", "verified": True,
                           "selected": True, "observedAccountUuid": "acct", "observedOrganizationUuid": "org"},
            "windows": [{"kind": "fiveHour", "leftPercent": 90}, {"kind": "weekly", "leftPercent": 50}]}


class GateTests(unittest.TestCase):
    def test_fresh_positive_exact_membership(self):
        self.assertEqual(runtime.gate(account(), "claude-fable-5-1", now=1000), [])

    def test_unknown_is_not_zero_or_available(self):
        row = account(); row["windows"] = []
        self.assertIn("missing_limits", runtime.gate(row, "claude-fable-5-1", now=1000))

    def test_stale_failed_future_and_exhausted_are_blocked(self):
        for update, code in [({"asOf": 1}, "stale_limits"), ({"error": "offline"}, "refresh_failed"),
                             ({"asOf": 1100}, "stale_limits")]:
            row = account(); row.update(update)
            self.assertIn(code, runtime.gate(row, "claude-fable-5-1", now=1000))
        row = account(); row["windows"][0]["leftPercent"] = 0
        self.assertIn("quota_exhausted", runtime.gate(row, "claude-fable-5-1", now=1000))

    def test_model_specific_limit_is_enforced(self):
        row = account(); row["windows"].append({"kind": "weekly", "label": "Fable 5.1", "leftPercent": 0})
        self.assertIn("quota_exhausted", runtime.gate(row, "claude-fable-5-1", now=1000))
        row["windows"][-1]["label"] = "Sonnet"
        self.assertEqual(runtime.gate(row, "claude-fable-5-1", now=1000), [])

    def test_observed_wrong_org_cannot_be_selected(self):
        row = account(); row["membership"]["observedOrganizationUuid"] = "other"
        self.assertIn("membership_not_selected", runtime.gate(row, "claude-fable-5-1", now=1000))

    def test_identity_unknown_and_model_not_supported(self):
        row = account(); row["membership"].pop("organizationUuid")
        self.assertIn("identity_unverified", runtime.gate(row, "claude-fable-5-1", now=1000))
        self.assertIn("model_not_supported", runtime.gate(account(), "auto", now=1000))


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.root = Path(self.tmp.name)
        self.worktree = self.root / "repo"; self.worktree.mkdir()
        self.row = account(); self.row["profilePath"] = str(self.root / "profile")
        self.engine = runtime.Runtime(self.root / "state", lambda refresh: [copy.deepcopy(self.row)], now=lambda: 1000)
        self.args = {"taskId": "review-1", "objective": "Review the fixture", "worktree": str(self.worktree),
                     "accountId": "row-1", "sourceRevision": "abc123", "mode": "read", "model": "claude-fable-5-1",
                     "effort": "max", "speed": "standard", "workflow": "review", "maxRounds": 2}

    def tearDown(self): self.tmp.cleanup()

    def prepare(self, **updates):
        args = dict(self.args); args.update(updates)
        if args["mode"] == "write": args["workflow"] = "implement"
        return self.engine.prepare(args)

    def test_prepare_is_idempotent_but_cannot_change_task(self):
        first = self.prepare(); second = self.prepare()
        self.assertEqual(first["id"], second["id"])
        self.assertEqual(first["state"], "needs_desktop_execution")
        with self.assertRaises(runtime.TaskError): self.prepare(objective="Different objective")

    def test_write_lease_excludes_other_work_and_canonical_aliases(self):
        self.prepare(mode="write")
        alias = self.root / "alias"; alias.symlink_to(self.worktree, target_is_directory=True)
        with self.assertRaises(runtime.TaskError): self.prepare(taskId="review-2", worktree=str(alias))

    def test_readers_can_coexist_but_cannot_start_writer(self):
        self.prepare(); self.prepare(taskId="review-2")
        with self.assertRaises(runtime.TaskError): self.prepare(taskId="write-1", mode="write")

    def test_discussion_cannot_reserve_write_and_nested_paths_overlap(self):
        with self.assertRaises(runtime.TaskError): self.engine.prepare(dict(self.args, mode="write", workflow="discuss"))
        self.prepare(mode="write")
        nested = self.worktree / "child"; nested.mkdir()
        with self.assertRaises(runtime.TaskError): self.prepare(taskId="nested", worktree=str(nested))

    def test_blocked_task_does_not_take_lease(self):
        self.row["windows"][0]["leftPercent"] = 0
        self.assertEqual(self.prepare(mode="write")["state"], "blocked")
        self.row["windows"][0]["leftPercent"] = 50
        self.assertEqual(self.prepare(taskId="second", mode="write")["state"], "needs_desktop_execution")

    def test_restart_retains_claim_and_unknown_execution(self):
        self.prepare(mode="write")
        again = runtime.Runtime(self.root / "state", lambda refresh: [self.row], now=lambda: 1000)
        self.assertEqual(again.status("review-1")["state"], "needs_desktop_execution")
        with self.assertRaises(runtime.TaskError): again.prepare(dict(self.args, taskId="other", mode="write", workflow="implement"))

    def test_missing_settings_and_unbounded_rounds_rejected(self):
        for changes in ({"speed": "fast"}, {"effort": "high"}, {"maxRounds": 50}):
            with self.assertRaises(runtime.TaskError): self.prepare(**changes)

    def card(self, **changes):
        p = Path(self.row["profilePath"]) / "claude-code-sessions/acct/org/local_12345678-1234-1234-1234-123456789abc.json"
        p.parent.mkdir(parents=True, exist_ok=True)
        data = {"sessionId": p.stem, "cliSessionId": "12345678-1234-1234-1234-123456789def", "cwd": str(self.worktree),
                "model": "claude-fable-5-1", "effort": "max", "sessionSettings": {"ultracode": True}, "completedTurns": 1}
        data.update(changes); p.write_text(json.dumps(data)); return p.stem

    def evidence(self):
        p = self.root / "evidence.txt"; p.write_text("Observed settings readback"); os.utime(p, (1000,1000))
        return {"path": str(p), "source": "computer_use", "speed": "standard"}

    def test_card_model_is_verified_but_ultracode_is_not_speed(self):
        self.prepare(); session = self.card()
        with self.assertRaises(runtime.TaskError): self.engine.observe("review-1", session, None, 1)
        task = self.engine.observe("review-1", session, self.evidence(), 1)
        self.assertEqual(task["verification"]["model"], "native_card")
        self.assertEqual(task["verification"]["speed"], "caller_observed")
        self.assertEqual(task["state"], "observed")

    def test_wrong_card_cwd_model_and_symlink_are_rejected(self):
        self.prepare(); session = self.card(model="auto")
        with self.assertRaises(runtime.TaskError): self.engine.observe("review-1", session, self.evidence(), 1)
        self.card(cwd=str(self.root))
        with self.assertRaises(runtime.TaskError): self.engine.observe("review-1", session, self.evidence(), 1)
        self.card(); p = Path(self.row["profilePath"]) / "claude-code-sessions/acct/org" / (session + ".json")
        target = self.root / "card.json"; p.rename(target); p.symlink_to(target)
        with self.assertRaises(runtime.TaskError): self.engine.observe("review-1", session, self.evidence(), 1)

    def test_cancel_is_not_a_native_stop(self):
        self.prepare(); task = self.engine.cancel("review-1", 1)
        self.assertEqual(task["state"], "stop_required")
        self.assertFalse(task["nativeStopPerformed"])
        with self.assertRaises(runtime.TaskError): self.prepare(taskId="write-2", mode="write")

    def test_handoff_requires_stop_and_auto_resume_readback(self):
        self.prepare(); self.engine.cancel("review-1", 1)
        with self.assertRaises(runtime.TaskError): self.engine.release("review-1", self.evidence(), 1)
        evidence = dict(self.evidence(), stopped=True, autoResumeDisabled=True, scheduledRetriesCleared=True, accountId="row-1")
        task = self.engine.release("review-1", evidence, 1)
        self.assertEqual(task["state"], "released")
        self.assertEqual(task["stopVerification"], "caller_observed")
        self.assertEqual(self.prepare(taskId="next", mode="write")["state"], "needs_desktop_execution")

    def test_stale_release_and_cancel_cannot_unlock_resumed_attempt(self):
        self.prepare(mode="write")
        proof = dict(self.evidence(), stopped=True, autoResumeDisabled=True, scheduledRetriesCleared=True, accountId="row-1")
        self.engine.release("review-1", proof, 1)
        resumed = self.engine.resume("review-1", "row-1", 1)
        self.assertEqual(resumed["attempt"], 2)
        for mutation in (lambda: self.engine.release("review-1", proof, 1), lambda: self.engine.cancel("review-1", 1),
                         lambda: self.engine.resume("review-1", "row-1", 1)):
            with self.assertRaises(runtime.TaskError): mutation()
        self.assertTrue(self.engine.status("review-1")["leaseHeld"])

    def test_cancel_during_observation_cannot_be_overwritten(self):
        self.prepare(); session = self.card()
        def changed(refresh):
            self.engine.cancel("review-1", 1)
            return [self.row]
        self.engine.accounts = changed
        with self.assertRaises(runtime.TaskError): self.engine.observe("review-1", session, self.evidence(), 1)
        self.assertEqual(self.engine.status("review-1")["state"], "stop_required")

    def test_exact_session_is_exclusive_before_sending_work(self):
        self.prepare(); session = self.card()
        self.engine.observe("review-1", session, self.evidence(), 1)
        self.prepare(taskId="review-2")
        with self.assertRaises(runtime.TaskError): self.engine.observe("review-2", session, self.evidence(), 1)
        proof = dict(self.evidence(), stopped=True, autoResumeDisabled=True, scheduledRetriesCleared=True, accountId="row-1", sessionId="wrong")
        with self.assertRaises(runtime.TaskError): self.engine.release("review-1", proof, 1)

    def test_changed_identity_and_auth_refusal_do_not_rotate(self):
        self.prepare(); session = self.card()
        self.row["membership"].update(accountUuid="other", observedAccountUuid="other")
        with self.assertRaises(runtime.TaskError): self.engine.observe("review-1", session, self.evidence(), 1)
        self.row["needsSignIn"] = True
        self.prepare(taskId="auth-blocked")
        with self.assertRaises(runtime.TaskError): self.engine.resume("auth-blocked", "row-1", 1)

    def test_provider_refusal_and_unknown_failure_do_not_fallback(self):
        for index, error in enumerate(("HTTP 403", "offline", "unknown provider error")):
            self.row["error"] = error
            task_id = "failure-" + str(index)
            self.prepare(taskId=task_id)
            with self.assertRaises(runtime.TaskError): self.engine.resume(task_id, "funded-other", 1)

    def test_refusal_after_execution_is_rechecked_before_account_handoff(self):
        self.prepare(); session = self.card()
        self.engine.observe("review-1", session, self.evidence(), 1)
        self.row["error"] = "HTTP 403"
        with self.assertRaises(runtime.TaskError): self.engine.observe("review-1", session, self.evidence(), 1)
        self.assertEqual(self.engine.status("review-1")["blockedBy"], [])
        self.engine.cancel("review-1", 1)
        proof = dict(self.evidence(), stopped=True, autoResumeDisabled=True, scheduledRetriesCleared=True,
                     accountId="row-1", sessionId=session)
        self.engine.release("review-1", proof, 1)
        healthy = account(); healthy["id"] = "funded-other"
        self.engine.accounts = lambda refresh: [self.row, healthy]
        with self.assertRaises(runtime.TaskError): self.engine.resume("review-1", "funded-other", 1)
        self.assertEqual(self.engine.status("review-1")["attempt"], 1)
        self.assertFalse(self.engine.status("review-1")["leaseHeld"])

    def test_old_identity_change_after_release_cannot_handoff(self):
        self.prepare()
        proof = dict(self.evidence(), stopped=True, autoResumeDisabled=True, scheduledRetriesCleared=True, accountId="row-1")
        self.engine.release("review-1", proof, 1)
        healthy = account(); healthy["id"] = "funded-other"
        self.row["membership"].update(accountUuid="replaced", observedAccountUuid="replaced")
        self.engine.accounts = lambda refresh: [self.row, healthy]
        with self.assertRaises(runtime.TaskError): self.engine.resume("review-1", "funded-other", 1)

    def test_fresh_old_quota_exhaustion_allows_handoff(self):
        self.prepare()
        proof = dict(self.evidence(), stopped=True, autoResumeDisabled=True, scheduledRetriesCleared=True, accountId="row-1")
        self.engine.release("review-1", proof, 1)
        healthy = account(); healthy["id"] = "funded-other"
        self.row["windows"][0]["leftPercent"] = 0
        self.engine.accounts = lambda refresh: [self.row, healthy]
        resumed = self.engine.resume("review-1", "funded-other", 1)
        self.assertEqual(resumed["state"], "needs_desktop_execution")
        self.assertEqual(resumed["attempt"], 2)

    def test_stop_proof_requires_scheduled_retry_readback_and_freshness(self):
        self.prepare()
        proof = dict(self.evidence(), stopped=True, autoResumeDisabled=True, accountId="row-1")
        with self.assertRaises(runtime.TaskError): self.engine.release("review-1", proof, 1)
        proof["scheduledRetriesCleared"] = True
        os.utime(proof["path"], (1, 1))
        with self.assertRaises(runtime.TaskError): self.engine.release("review-1", proof, 1)

    def test_resume_preserves_scope_source_and_artifact_context(self):
        self.prepare(sources=["https://example.test/source"], scope="Discussion only", output="Short proposal")
        proof = dict(self.evidence(), stopped=True, autoResumeDisabled=True, scheduledRetriesCleared=True, accountId="row-1")
        self.engine.release("review-1", proof, 1)
        resumed = self.engine.resume("review-1", "row-1", 1)
        self.assertEqual(resumed["request"]["scope"], "Discussion only")
        self.assertEqual(resumed["request"]["sources"], ["https://example.test/source"])
        self.assertEqual(resumed["request"]["sourceRevision"], "abc123")

    def test_result_is_verified_artifact_not_claimed_native_completion(self):
        self.prepare(); self.engine.observe("review-1", self.card(), self.evidence(), 1)
        result = Path(self.engine.status("review-1")["outputDirectory"]) / "review.md"; result.write_text("Finding and evidence")
        task = self.engine.checkpoint("review-1", "Review complete", [str(result)], 1, 1)
        self.assertEqual(task["artifacts"][0]["sha256"], runtime.digest(result))
        self.assertEqual(task["state"], "observed")
        result.write_text("changed")
        with self.assertRaises(runtime.TaskError): self.engine.result("review-1")

    def test_read_review_output_cannot_require_repository_writes(self):
        self.prepare()
        path = self.worktree / "report.md"; path.write_text("pre-existing report")
        with self.assertRaises(runtime.TaskError): self.engine.checkpoint("review-1", "report", [str(path)], 1, 1)
        task = self.engine.status("review-1")
        self.assertFalse(Path(task["outputDirectory"]).is_relative_to(self.worktree))

    def test_state_paths_and_inputs_are_bounded(self):
        with self.assertRaises(runtime.TaskError): self.prepare(taskId="../bad")
        with self.assertRaises(runtime.TaskError): self.prepare(objective="x" * 70000)
        self.prepare()
        with self.assertRaises(runtime.TaskError): self.engine.checkpoint("review-1", "x", ["/etc/passwd"], 1, 1)


if __name__ == "__main__": unittest.main()
