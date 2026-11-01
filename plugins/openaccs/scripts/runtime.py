"""Task-scoped desktop handoffs. No auth access, model invocation, or background monitor."""
from contextlib import contextmanager
from datetime import datetime
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import time

MODEL = "claude-fable-5-1"
MAX_FILE = 16 * 1024 * 1024
MAX_RECORD = 1024 * 1024
ID = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\Z")
SESSION = re.compile(r"local_[0-9a-fA-F-]{36}\Z")


class TaskError(Exception):
    pass


def timestamp(value):
    try:
        result = float(value) if isinstance(value, (float, int)) else datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
        return result if math.isfinite(result) else None
    except (ValueError, TypeError, AttributeError, OverflowError):
        return None


def gate(row, model, now=None):
    """Fail closed. A ranking is not authorization or proof of available execution."""
    now = time.time() if now is None else now
    errors = []
    membership = row.get("membership") or {}
    expected = (membership.get("accountUuid"), membership.get("organizationUuid"))
    observed = (membership.get("observedAccountUuid"), membership.get("observedOrganizationUuid"))
    if row.get("provider") != "claude" or not all(expected) or membership.get("verified") is not True:
        errors.append("identity_unverified")
    if membership.get("selected") is not True or tuple(str(x).lower() for x in expected) != tuple(str(x).lower() for x in observed):
        errors.append("membership_not_selected")
    if model != MODEL:
        errors.append("model_not_supported")
    if row.get("needsSignIn"):
        errors.append("authentication_required")
    if row.get("needsSignIn") or row.get("error"):
        errors.append("refresh_failed")
    as_of = timestamp(row.get("asOf"))
    if as_of is None or not -30 <= now - as_of <= 300:
        errors.append("stale_limits")
    windows = row.get("windows") or []
    global_kinds = {w.get("kind") for w in windows if isinstance(w, dict) and not w.get("label")}
    if not {"fiveHour", "weekly"}.issubset(global_kinds):
        errors.append("missing_limits")
    for window in windows:
        if not isinstance(window, dict):
            errors.append("invalid_limits"); continue
        label = str(window.get("label") or "").lower()
        if label and not ("fable" in label or "all models" in label):
            # Known unrelated model windows do not constrain Fable. Unknown scopes are not guessed.
            if any(name in label for name in ("opus", "sonnet", "haiku", "mythos")):
                continue
            errors.append("unknown_quota_scope"); continue
        left = window.get("leftPercent")
        if isinstance(left, bool) or not isinstance(left, (int, float)) or not math.isfinite(left) or not 0 <= left <= 100:
            errors.append("invalid_limits")
        elif left <= 0:
            errors.append("quota_exhausted")
    return sorted(set(errors))


def clean_account(row):
    fields = ("id", "provider", "label", "asOf", "needsSignIn", "error", "pid", "windowIDs", "state", "profilePath", "windows")
    result = {k: row[k] for k in fields if k in row}
    membership = row.get("membership") or {}
    result["membership"] = {k: membership[k] for k in ("accountUuid", "organizationUuid", "email", "organizationName", "observedAccountUuid", "observedOrganizationUuid", "verified", "selected") if k in membership}
    result["execution"] = "desktop_only"
    result["cliExecutionVerified"] = False
    result["cliAuthentication"] = "not_checked"
    return result


def accounts_from_cli(refresh=False):
    executable = Path.home() / ".local/bin/openaccs"
    command = [str(executable), "refresh" if refresh else "status", "--json"]
    try:
        with tempfile.TemporaryFile() as output, tempfile.TemporaryFile() as errors:
            child = subprocess.Popen(command, stdout=output, stderr=errors, stdin=subprocess.DEVNULL)
            try:
                deadline = time.monotonic() + (90 if refresh else 20)
                while child.poll() is None:
                    if time.monotonic() >= deadline or max(os.fstat(output.fileno()).st_size, os.fstat(errors.fileno()).st_size) > MAX_RECORD:
                        raise subprocess.TimeoutExpired(command, deadline)
                    time.sleep(0.05)
            except subprocess.TimeoutExpired:
                child.terminate()
                try: child.wait(timeout=2)
                except subprocess.TimeoutExpired: child.kill(); child.wait(timeout=2)
                raise TaskError("OpenAccs did not answer within the bounded request timeout")
            if child.returncode:
                raise TaskError("OpenAccs command failed; inspect the app's status")
            output.seek(0); raw = output.read(MAX_RECORD + 1)
            if len(raw) > MAX_RECORD: raise TaskError("OpenAccs response is too large")
            reply = json.loads(raw)
            if reply.get("error"): raise TaskError("OpenAccs could not refresh account state")
            return [clean_account(row) for row in reply.get("accounts", []) if row.get("provider") == "claude"]
    except (OSError, ValueError) as exc:
        raise TaskError("OpenAccs is unavailable or returned invalid JSON") from exc


def absolute_path(path):
    file = Path(path).expanduser().absolute()
    # macOS's system aliases are expected in tool-created artifact paths.
    if os.uname().sysname == "Darwin":
        for alias in ("/var", "/tmp"):
            if str(file).startswith(alias + "/"):
                file = Path("/private" + str(file)); break
    return file


def checked_file(path, limit=MAX_FILE):
    file = absolute_path(path)
    if file.resolve() != file:
        raise TaskError("Evidence and result files must not traverse symlinks")
    try:
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
        fd = os.open(file, flags)
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            os.close(fd); raise TaskError("File must be a bounded regular file")
        return file, fd
    except OSError as exc:
        raise TaskError("Evidence or result file is not readable") from exc


def file_bytes(path, limit=MAX_FILE):
    _, fd = checked_file(path, limit)
    with os.fdopen(fd, "rb") as f:
        data = f.read(limit + 1)
    if len(data) > limit: raise TaskError("File exceeded the size limit while reading")
    return data


def digest(path):
    return hashlib.sha256(file_bytes(path)).hexdigest()


def bounded_text(value, name, maximum=65536):
    if not isinstance(value, str) or not value.strip() or len(value) > maximum:
        raise TaskError(name + " must be nonempty and within its size limit")
    return value.strip()


def source_revision(worktree, expected):
    try:
        run = subprocess.run(["/usr/bin/git", "-C", str(worktree), "rev-parse", "--verify", "HEAD"],
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5,
                             env={key: value for key, value in os.environ.items() if not key.startswith("GIT_")})
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise TaskError("Cannot verify the source revision") from exc
    if run.returncode != 0:
        return {"revision": expected, "verification": "caller_provided_non_git"}
    head = run.stdout.strip()
    if not re.fullmatch(r"[a-fA-F0-9]{7,64}", expected) or not head.lower().startswith(expected.lower()):
        raise TaskError("Source revision does not match this worktree's HEAD")
    return {"revision": head, "verification": "git_head"}


class Runtime:
    def __init__(self, root=None, accounts=accounts_from_cli, now=time.time):
        self.root = absolute_path(root or Path.home() / "Library/Application Support/OpenAccs/Tasks")
        self.accounts = accounts
        self.now = now

    @contextmanager
    def locked(self):
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        if self.root.resolve() != self.root or self.root.stat().st_uid != os.getuid():
            raise TaskError("Task storage must be a private, owned directory without symlinks")
        os.chmod(self.root, 0o700)
        fd = os.open(self.root / ".lock", os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN); os.close(fd)

    def path(self, task_id):
        if not isinstance(task_id, str) or not ID.fullmatch(task_id): raise TaskError("Invalid task ID")
        return self.root / (task_id + ".json")

    def read(self, task_id):
        try: return json.loads(file_bytes(self.path(task_id), MAX_RECORD))
        except (OSError, ValueError) as exc: raise TaskError("Task record is unavailable") from exc

    def save(self, task):
        task["updatedAt"] = self.now()
        payload = json.dumps(task, ensure_ascii=False, sort_keys=True, indent=2).encode()
        if len(payload) > MAX_RECORD: raise TaskError("Task checkpoint is too large")
        fd, tmp = tempfile.mkstemp(dir=self.root, prefix=".write-")
        try:
            with os.fdopen(fd, "wb") as file:
                file.write(payload); file.flush(); os.fsync(file.fileno())
            os.replace(tmp, self.path(task["id"]))
        finally:
            if os.path.exists(tmp): os.unlink(tmp)

    def row(self, account_id, refresh):
        return self.find_account(self.accounts(refresh), account_id)

    @staticmethod
    def find_account(rows, account_id):
        found = [row for row in rows if row.get("id") == account_id]
        if len(found) != 1: raise TaskError("Exact saved account ID is unavailable")
        return clean_account(found[0])

    def all(self):
        files = list(self.root.glob("*.json"))
        if len(files) > 1000: raise TaskError("Task storage needs archiving before adding more tasks")
        return [self.read(file.stem) for file in files]

    def reserve(self, task):
        for existing in self.all():
            if existing["id"] == task["id"] or not existing.get("leaseHeld"): continue
            old = Path(existing["request"]["worktree"]); new = Path(task["request"]["worktree"])
            overlap = old.is_relative_to(new) or new.is_relative_to(old)
            if overlap and (existing["request"]["mode"] == "write" or task["request"]["mode"] == "write"):
                raise TaskError("Worktree is owned by task " + existing["id"])
        task["leaseHeld"] = True

    def prepare(self, args):
        task_id = args.get("taskId"); self.path(task_id)
        worktree = Path(bounded_text(args.get("worktree"), "worktree", 4096)).expanduser().resolve()
        if not worktree.is_dir(): raise TaskError("Worktree must exist")
        if worktree in (Path("/"), Path.home().resolve()): raise TaskError("Use a scoped project worktree")
        sources = args.get("sources", [])
        if not isinstance(sources, list) or len(sources) > 20: raise TaskError("At most 20 context sources")
        sources = [bounded_text(value, "source", 4096) for value in sources]
        request = {"objective": bounded_text(args.get("objective"), "objective"), "worktree": str(worktree),
                   "accountId": bounded_text(args.get("accountId"), "accountId", 128),
                   "sourceRevision": bounded_text(args.get("sourceRevision"), "sourceRevision", 200),
                   "mode": args.get("mode", "read"), "model": args.get("model"), "effort": args.get("effort"),
                   "speed": args.get("speed"), "workflow": args.get("workflow", "review"), "maxRounds": args.get("maxRounds", 2),
                   "sources": sources,
                   "scope": bounded_text(args.get("scope", "Read and report only; no repository edits or external sends" if args.get("mode", "read") == "read" else "Only the requested worktree change; no external sends, commits or deployment"), "scope", 8192),
                   "output": bounded_text(args.get("output", "Evidence-led response and local result artifact"), "output", 4096)}
        if request["mode"] not in ("read", "write") or request["workflow"] not in ("review", "critique", "discuss", "debate", "implement"):
            raise TaskError("Unsupported task mode or workflow")
        if request["mode"] == "write" and request["workflow"] != "implement":
            raise TaskError("Discussion and review workflows cannot own repository writes")
        if request["model"] != MODEL or request["effort"] != "max" or request["speed"] != "standard":
            raise TaskError("Explicit Fable 5.1, Max effort and Standard speed are required")
        if type(request["maxRounds"]) is not int or not 1 <= request["maxRounds"] <= 4:
            raise TaskError("Choose one to four finite rounds")
        with self.locked():
            if self.path(task_id).exists():
                task = self.read(task_id)
                if task["request"] != request: raise TaskError("Task ID already belongs to a different request")
                return task
        row = self.row(request["accountId"], True)
        revision = source_revision(worktree, request["sourceRevision"])
        blocked = gate(row, request["model"], self.now())
        task = {"id": task_id, "request": request, "target": row, "state": "blocked" if blocked else "needs_desktop_execution",
                "blockedBy": blocked, "leaseHeld": False, "createdAt": self.now(), "round": 0, "artifacts": [],
                "nativeLaunchPerformed": False, "nativeStopPerformed": False, "attempt": 1, "source": revision,
                "disposition": "pending", "outputDirectory": str(self.root / task_id / "artifacts")}
        with self.locked():
            if self.path(task_id).exists():
                existing = self.read(task_id)
                if existing["request"] != request: raise TaskError("Task ID was claimed concurrently")
                return existing
            if not blocked: self.reserve(task)
            output = Path(task["outputDirectory"])
            output.mkdir(parents=True, exist_ok=True, mode=0o700)
            if output.resolve() != output: raise TaskError("Task output directory cannot traverse symlinks")
            self.save(task)
        return task

    @staticmethod
    def check_attempt(task, expected_attempt):
        if type(expected_attempt) is not int or expected_attempt != task.get("attempt"):
            raise TaskError("Task attempt changed; read status before mutating ownership")

    def evidence(self, evidence, stop=False):
        if not isinstance(evidence, dict) or evidence.get("source") != "computer_use":
            raise TaskError("A computer-use readback artifact is required")
        if stop and (evidence.get("stopped") is not True or evidence.get("autoResumeDisabled") is not True or evidence.get("scheduledRetriesCleared") is not True):
            raise TaskError("Verify the old job stopped, auto-resume disabled and all scheduled retries cleared before releasing ownership")
        if not stop and evidence.get("speed") != "standard":
            raise TaskError("Read back Standard speed explicitly; Ultracode is not speed")
        path = bounded_text(evidence.get("path"), "evidence path", 4096)
        try: age = self.now() - absolute_path(path).stat().st_mtime
        except OSError as exc: raise TaskError("Readback artifact is unavailable") from exc
        if not -30 <= age <= 300: raise TaskError("Capture fresh computer-use readback within five minutes")
        result = {"path": path, "sha256": digest(path), "source": "computer_use", "verification": "caller_observed", "recordedAt": self.now()}
        if stop: result.update(stopped=True, autoResumeDisabled=True, scheduledRetriesCleared=True)
        else: result["speed"] = "standard"
        return result

    def observe(self, task_id, session_id, speed_evidence, expected_attempt):
        if not isinstance(session_id, str) or not SESSION.fullmatch(session_id): raise TaskError("Use the exact local desktop session UUID")
        proof = self.evidence(speed_evidence)
        with self.locked(): task = self.read(task_id)
        self.check_attempt(task, expected_attempt)
        if task["state"] not in ("needs_desktop_execution", "observed"):
            raise TaskError("Cancelled or released task cannot be observed as ready")
        if not task.get("leaseHeld"): raise TaskError("Task does not own an execution lease")
        row = self.row(task["target"]["id"], False)
        if gate(row, task["request"]["model"], self.now()): raise TaskError("Target identity or quota is no longer eligible")
        membership = row["membership"]
        previous = task["target"]["membership"]
        if (membership.get("accountUuid"), membership.get("organizationUuid")) != (previous.get("accountUuid"), previous.get("organizationUuid")):
            raise TaskError("Saved account membership changed")
        if not isinstance(row.get("pid"), int) or row["pid"] <= 0: raise TaskError("No observed desktop process")
        profile = row.get("profilePath")
        if not profile: raise TaskError("OpenAccs has not provided the exact profile path")
        parts = [membership["accountUuid"], membership["organizationUuid"]]
        if any(not ID.fullmatch(p) for p in parts): raise TaskError("Invalid membership path")
        card_path = Path(profile) / "claude-code-sessions" / parts[0] / parts[1] / (session_id + ".json")
        raw_card = file_bytes(card_path, MAX_RECORD)
        try: card = json.loads(raw_card)
        except ValueError as exc: raise TaskError("Invalid desktop session card") from exc
        if card.get("sessionId") != session_id or Path(str(card.get("cwd", ""))).resolve() != Path(task["request"]["worktree"]):
            raise TaskError("Desktop session does not match the exact task worktree")
        if card.get("model") != task["request"]["model"] or card.get("effort") != task["request"]["effort"]:
            raise TaskError("Desktop model and effort do not match the task")
        with self.locked():
            current = self.read(task_id)
            if current.get("attempt") != task["attempt"] or current["state"] != task["state"] or not current.get("leaseHeld"):
                raise TaskError("Task ownership changed during verification")
            if current.get("sessionId") != task.get("sessionId") or current.get("sessionId") not in (None, session_id):
                raise TaskError("An attempt cannot change its bound session without a stopped handoff")
            for other in self.all():
                if other["id"] != task_id and other.get("leaseHeld") and other.get("sessionId") == session_id:
                    raise TaskError("Desktop session is already owned by another task")
            current.update(state="observed", sessionId=session_id, cliSessionId=card.get("cliSessionId"), target=row,
                           card={"path": str(card_path), "sha256": hashlib.sha256(raw_card).hexdigest(), "completedTurns": card.get("completedTurns")},
                           speedEvidence=proof, verification={"membership": "openaccs", "model": "native_card", "effort": "native_card", "speed": "caller_observed"})
            self.save(current); return current

    def checkpoint(self, task_id, summary, artifacts, round_number, expected_attempt, disposition="pending"):
        summary = bounded_text(summary, "summary", 16384)
        if disposition not in ("pending", "accepted", "revise", "rejected", "needs_decision"):
            raise TaskError("Unsupported review disposition")
        if not isinstance(artifacts, list) or len(artifacts) > 20: raise TaskError("At most 20 artifacts per checkpoint")
        with self.locked():
            task = self.read(task_id)
            self.check_attempt(task, expected_attempt)
            if not task.get("leaseHeld"): raise TaskError("Task has no lease")
            if type(round_number) is not int or not task["round"] <= round_number <= task["request"]["maxRounds"]:
                raise TaskError("Round must advance within the finite task budget")
            results = []
            for name in artifacts:
                path = absolute_path(bounded_text(name, "artifact path", 4096))
                allowed = [Path(task["outputDirectory"])]
                if task["request"]["mode"] == "write": allowed.append(Path(task["request"]["worktree"]))
                if not any(path.is_relative_to(root) for root in allowed):
                    raise TaskError("Result artifacts must stay in the task output directory or explicitly writable worktree")
                results.append({"path": str(path), "sha256": digest(path)})
            task.update(summary=summary, artifacts=results, round=round_number, disposition=disposition)
            self.save(task); return task

    def cancel(self, task_id, expected_attempt):
        with self.locked():
            task = self.read(task_id)
            self.check_attempt(task, expected_attempt)
            if task.get("leaseHeld"): task["state"] = "stop_required"
            task["nativeStopPerformed"] = False
            task["nextAction"] = "Stop only this desktop job, disable its auto-resume, capture readback, then release. Do not restart the profile."
            self.save(task); return task

    def release(self, task_id, stop_evidence, expected_attempt):
        proof = self.evidence(stop_evidence, stop=True)
        with self.locked():
            task = self.read(task_id)
            self.check_attempt(task, expected_attempt)
            if stop_evidence.get("accountId") != task["target"]["id"] or stop_evidence.get("sessionId") != task.get("sessionId"):
                raise TaskError("Stop readback must identify this exact account and observed session")
            proof.update(taskId=task_id, attempt=expected_attempt, accountId=task["target"]["id"], sessionId=task.get("sessionId"))
            task.update(state="released", leaseHeld=False, stopEvidence=proof, stopVerification="caller_observed")
            self.save(task); return task

    def resume(self, task_id, account_id, expected_attempt):
        with self.locked():
            task = self.read(task_id)
            self.check_attempt(task, expected_attempt)
            if task.get("leaseHeld"): raise TaskError("Release the previous executor with stop readback before resuming")
            if task["state"] not in ("blocked", "released"): raise TaskError("Task is not resumable")
            if set(task.get("blockedBy", [])) - {"quota_exhausted"}:
                raise TaskError("Resolve the identity, authentication, provider or refresh failure; do not rotate accounts as a workaround")
        revision = source_revision(task["request"]["worktree"], task["request"]["sourceRevision"])
        # Recheck both memberships from one refresh. Historical success cannot turn a later
        # authentication, provider or identity refusal into an account-rotation opportunity.
        rows = self.accounts(True)
        if account_id != task["target"]["id"]:
            old = self.find_account(rows, task["target"]["id"])
            intended = task["target"]["membership"]
            current = old["membership"]
            same_identity = all(str(current.get(key, "")).lower() == str(intended.get(key, "")).lower()
                                for key in ("accountUuid", "organizationUuid"))
            same_login = str(current.get("observedAccountUuid", "")).lower() == str(intended.get("accountUuid", "")).lower()
            # A stopped membership may no longer be selected in its shared desktop window.
            old_failures = set(gate(old, task["request"]["model"], self.now())) - {"quota_exhausted", "membership_not_selected"}
            if not same_identity or not same_login or old_failures:
                raise TaskError("Previous membership identity, authentication, provider response or quota freshness failed; no account handoff")
        row = self.find_account(rows, account_id)
        blocked = gate(row, task["request"]["model"], self.now())
        with self.locked():
            current = self.read(task_id)
            if current.get("leaseHeld") or current["attempt"] != task["attempt"]: raise TaskError("Task was resumed concurrently")
            previous = {"accountId": current["target"]["id"], "sessionId": current.get("sessionId"), "stopEvidence": current.get("stopEvidence")}
            current.setdefault("previousExecutors", []).append(previous)
            if len(current["previousExecutors"]) > 8: raise TaskError("Handoff budget exhausted; inspect the task before continuing")
            for key in ("sessionId", "cliSessionId", "card", "verification", "speedEvidence", "stopEvidence", "stopVerification", "nextAction"):
                current.pop(key, None)
            current.update(target=row, state="blocked" if blocked else "needs_desktop_execution", blockedBy=blocked, attempt=current["attempt"] + 1, source=revision)
            if not blocked: self.reserve(current)
            self.save(current); return current

    def status(self, task_id):
        with self.locked(): return self.read(task_id)

    def result(self, task_id):
        task = self.status(task_id)
        results = []
        for item in task.get("artifacts", []):
            data = file_bytes(item["path"])
            if hashlib.sha256(data).hexdigest() != item["sha256"]: raise TaskError("Result artifact changed since checkpoint")
            results.append(dict(item, text=data[:65536].decode("utf-8", errors="replace"), truncated=len(data) > 65536))
        return {"id": task_id, "state": task["state"], "summary": task.get("summary"), "results": results,
                "verification": task.get("verification", {}), "leaseHeld": task.get("leaseHeld"),
                "nativeCompletionVerified": False, "disposition": task.get("disposition"), "source": task.get("source"),
                "scope": task["request"].get("scope")}
