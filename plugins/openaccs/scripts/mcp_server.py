#!/usr/bin/env python3
"""Native local MCP over newline-delimited stdio; all stdout is protocol."""
import json
from pathlib import Path
import signal
import subprocess
import sys
import threading
from runtime import Runtime, TaskError, accounts_from_cli, gate, MAX_RECORD

TEXT = {"type": "string"}
WORKER_COMMAND = [sys.executable, str(Path(__file__).resolve()), "--request-worker"]
TASK = {"taskId": TEXT}
MUTATION = dict(TASK, expectedAttempt={"type": "integer", "minimum": 1})
EVIDENCE = {"type": "object", "properties": {"path": TEXT, "source": {"type": "string", "enum": ["computer_use"]},
           "speed": {"type": "string", "enum": ["standard"]}, "stopped": {"type": "boolean"}, "autoResumeDisabled": {"type": "boolean"}, "scheduledRetriesCleared": {"type": "boolean"},
           "accountId": TEXT, "sessionId": TEXT},
           "required": ["path", "source"], "additionalProperties": False}


def schema(properties, required=None):
    return {"type": "object", "properties": properties, "required": list(properties) if required is None else required, "additionalProperties": False}


def tool(name, description, properties, required=None, read_only=False):
    return {"name": name, "description": description, "inputSchema": schema(properties, required),
            "annotations": {"readOnlyHint": read_only, "destructiveHint": False, "openWorldHint": False}}


TOOLS = [
    tool("cli_accounts", "List Claude and Codex CLI accounts, native model catalogs and quota status. Refresh verifies sign-in without sending a model prompt. Unknown quota is distinct from exhausted quota.", {"refresh": {"type": "boolean"}}, [], True),
    tool("cli_login_plan", "Return the official isolated CLI sign-in command for an exact saved account. Does not start login or copy credentials.", {"accountId": TEXT}, read_only=True),
    tool("cli_run", "Run a task until completion, cancellation or provider failure, with no default time or turn cap. Use the selected native CLI account (default), accountId:auto for best available quota, or an exact account UUID. Keeps the requested provider, model and effort. Verified Claude sign-in can run with unknown quota; native limits still apply. Never rotates accounts after dispatch.",
         {"taskId": TEXT, "accountId": {"type": "string", "default": "selected", "description": "selected, auto, or exact OpenAccs account UUID"}, "worktree": TEXT, "sourceRevision": TEXT, "prompt": TEXT,
          "mode": {"type": "string", "enum": ["read", "write"]}, "model": TEXT,
          "effort": {"type": "string", "enum": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]}, "speed": {"type": "string", "enum": ["standard"]},
          "timeoutSeconds": {"type": "integer", "minimum": 0, "default": 0, "description": "Optional time limit in seconds; omit or use 0 to run until completion"},
          "maxTurns": {"type": "integer", "minimum": 0, "default": 0, "description": "Optional Claude turn limit; omit or use 0 for no turn cap"}},
         ["taskId", "worktree", "sourceRevision", "prompt", "mode", "model", "effort", "speed"]),
    tool("cli_result", "Read a CLI run and verify its output artifact. Never reruns it.", TASK, read_only=True),
    tool("accounts_list", "Read exact Claude membership identity, desktop target and quota. Refresh queries OpenAccs; never signs in or launches agents.", {"refresh": {"type": "boolean"}}, [], True),
    tool("task_prepare", "Refresh quotas and reserve a finite task. Returns needs_desktop_execution; this tool never launches Claude or changes auth.",
         {"taskId": TEXT, "objective": TEXT, "worktree": TEXT, "accountId": TEXT, "sourceRevision": TEXT,
          "mode": {"type": "string", "enum": ["read", "write"]}, "model": {"type": "string", "enum": ["claude-fable-5-1"]},
          "effort": {"type": "string", "enum": ["max"]}, "speed": {"type": "string", "enum": ["standard"]},
          "workflow": {"type": "string", "enum": ["review", "critique", "discuss", "debate", "implement"]}, "maxRounds": {"type": "integer", "minimum": 1, "maximum": 4},
          "sources": {"type": "array", "items": TEXT, "maxItems": 20}, "scope": TEXT, "output": TEXT},
         ["taskId", "objective", "worktree", "accountId", "sourceRevision", "mode", "model", "effort", "speed", "workflow", "maxRounds"]),
    tool("task_observe", "Verify exact desktop card membership/worktree/model/effort. Standard-speed evidence remains explicitly caller-observed, not native verification.",
         dict(MUTATION, sessionId=TEXT, speedEvidence=EVIDENCE)),
    tool("task_checkpoint", "Save a bounded round summary and hash task-output artifacts (or an explicitly writable worktree). Does not claim native completion.",
         dict(MUTATION, summary=TEXT, artifacts={"type": "array", "items": TEXT, "maxItems": 20}, round={"type": "integer", "minimum": 0, "maximum": 4},
              disposition={"type": "string", "enum": ["pending", "accepted", "revise", "rejected", "needs_decision"]}), ["taskId", "expectedAttempt", "summary", "artifacts", "round"]),
    tool("task_status", "Read the durable checkpoint. Old task ownership survives a client restart until explicitly released.", TASK, read_only=True),
    tool("tasks_list", "List owned and blocked tasks for recovery. No background monitor.", {}, read_only=True),
    tool("task_result", "Read checkpointed result artifacts after verifying their hashes. Native completion is not inferred.", TASK, read_only=True),
    tool("task_cancel", "Request a task stop and retain its lease. It does NOT stop Claude. Use exact-session computer use; never restart the profile.", MUTATION),
    tool("task_release", "Release ownership only after caller-observed evidence says the exact old job stopped and auto-resume is disabled. Evidence is recorded, not automatically interpreted.", dict(MUTATION, stopEvidence=EVIDENCE)),
    tool("task_resume", "Refresh and gate a new exact membership after previous ownership was released. Preserves objective/worktree/revision/artifacts; never launches automatically.", dict(MUTATION, accountId=TEXT)),
]


def validate(value, spec):
    kind = spec.get("type")
    valid = {"object": isinstance(value, dict), "array": isinstance(value, list), "string": isinstance(value, str),
             "integer": type(value) is int, "boolean": type(value) is bool}.get(kind, False)
    if not valid: raise TaskError("Invalid tool argument type")
    if "enum" in spec and value not in spec["enum"]: raise TaskError("Unsupported tool argument value")
    if kind == "object":
        properties = spec.get("properties", {})
        if any(k not in value for k in spec.get("required", [])): raise TaskError("Missing required tool argument")
        if spec.get("additionalProperties") is False and any(k not in properties for k in value): raise TaskError("Unknown tool argument")
        for key, item in value.items(): validate(item, properties[key])
    if kind == "array":
        if len(value) > spec.get("maxItems", 100): raise TaskError("Too many list items")
        for item in value: validate(item, spec["items"])
    if kind == "integer" and (("minimum" in spec and value < spec["minimum"]) or ("maximum" in spec and value > spec["maximum"])):
        raise TaskError("Numeric argument out of range")
    if kind == "string" and len(value) > 65536: raise TaskError("Text argument too long")


def call(name, args, engine):
    definition = next((item for item in TOOLS if item["name"] == name), None)
    if not definition: raise TaskError("Unknown tool")
    validate(args, definition["inputSchema"])
    if name.startswith("cli_"):
        from cli_runtime import CLIEngine
        cli = CLIEngine(runtime=engine)
        if name == "cli_accounts": return cli.accounts(refresh=args.get("refresh", False))
        if name == "cli_login_plan": return cli.login_plan(args["accountId"])
        if name == "cli_run": return cli.run(args)
        if name == "cli_result": return cli.result(args["taskId"])
    if name in {"task_prepare", "task_observe", "task_checkpoint", "task_cancel", "task_release", "task_resume"} and args.get("taskId", "").startswith("cli-"):
        raise TaskError("CLI runs own their lifecycle; desktop mutations cannot change them")
    if name == "accounts_list":
        return {"accounts": [dict(row, blockedBy=gate(row, "claude-fable-5-1")) for row in accounts_from_cli(args.get("refresh", False))], "execution": "desktop_only"}
    if name == "task_prepare": return engine.prepare(args)
    if name == "tasks_list":
        with engine.locked():
            return [{"id": t["id"], "state": t["state"], "worktree": t["request"]["worktree"], "leaseHeld": t.get("leaseHeld"), "updatedAt": t["updatedAt"]} for t in engine.all()]
    task_id = args["taskId"]
    if name == "task_observe": return engine.observe(task_id, args["sessionId"], args["speedEvidence"], args["expectedAttempt"])
    if name == "task_checkpoint": return engine.checkpoint(task_id, args["summary"], args["artifacts"], args["round"], args["expectedAttempt"], args.get("disposition", "pending"))
    if name == "task_status": return engine.status(task_id)
    if name == "task_result": return engine.result(task_id)
    if name == "task_cancel": return engine.cancel(task_id, args["expectedAttempt"])
    if name == "task_release": return engine.release(task_id, args["stopEvidence"], args["expectedAttempt"])
    if name == "task_resume": return engine.resume(task_id, args["accountId"], args["expectedAttempt"])


def reply(request, engine):
    request_id = request.get("id")
    if "id" not in request: return None
    method = request.get("method")
    if method == "initialize":
        result = {"protocolVersion": "2024-11-05", "capabilities": {"tools": {}}, "serverInfo": {"name": "openaccs", "version": "0.2.1"},
                  "instructions": "Use cli_run with accountId:selected (default), auto for best available quota, or an exact UUID. Runs have no default time or turn cap; omit timeoutSeconds and maxTurns unless explicitly requested. Unknown Claude quota does not require extra permission when native sign-in is verified. Preserve model, effort, Standard speed and existing job ownership. Desktop task tools remain advisory."}
    elif method == "ping": result = {}
    elif method == "tools/list": result = {"tools": TOOLS}
    elif method == "tools/call":
        try:
            params = request.get("params") or {}
            value = call(params.get("name"), params.get("arguments", {}), engine)
            result = {"content": [{"type": "text", "text": json.dumps(value, ensure_ascii=False)}], "isError": False}
        except TaskError as exc:
            result = {"content": [{"type": "text", "text": str(exc)}], "isError": True}
        except (OSError, ValueError, KeyError, TypeError):
            result = {"content": [{"type": "text", "text": "Task state is unavailable or invalid; no execution was started."}], "isError": True}
    else:
        return {"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "Method not found"}}
    return {"jsonrpc": "2.0", "id": request_id, "result": result}


def worker():
    # Run CLIEngine on this process's main thread, retaining its signal cleanup.
    def interrupted(signum, frame): raise KeyboardInterrupt()
    signal.signal(signal.SIGTERM, interrupted)
    try:
        request = json.loads(sys.stdin.buffer.readline(MAX_RECORD + 1))
        response = reply(request, Runtime())
        if response is not None:
            sys.stdout.write(json.dumps(response, ensure_ascii=False) + "\n"); sys.stdout.flush()
    except KeyboardInterrupt:
        pass


def main():
    engine = Runtime()
    jobs = {}
    lock = threading.Lock()

    def write(response):
        if response is not None:
            with lock:
                sys.stdout.write(json.dumps(response, ensure_ascii=False) + "\n"); sys.stdout.flush()

    def collect(request_id, process, line):
        try:
            output, _ = process.communicate(line)
            if output:
                write(json.loads(output))
            else:
                write({"jsonrpc": "2.0", "id": request_id, "error": {
                    "code": -32800, "message": "Request stopped; inspect its recorded task before retrying."}})
        except (OSError, ValueError):
            # A disconnected client has no channel for a result; durable task state remains.
            pass
        finally:
            with lock:
                jobs.pop(request_id, None)

    def stop(signum, frame): raise SystemExit(128 + signum)
    previous = signal.signal(signal.SIGTERM, stop)
    try:
        while True:
            line = sys.stdin.buffer.readline(MAX_RECORD + 1)
            if not line or len(line) > MAX_RECORD: return
            try:
                request = json.loads(line)
                if not isinstance(request, dict) or request.get("jsonrpc") != "2.0": raise ValueError()
                if "id" in request and type(request["id"]) not in (int, str): raise ValueError()
                if request.get("method") == "notifications/cancelled":
                    request_id = (request.get("params") or {}).get("requestId")
                    if type(request_id) in (int, str):
                        with lock:
                            job = jobs.get(request_id)
                            if job and job[0].poll() is None: job[0].terminate()
                    continue
                if request.get("method") == "tools/call" and "id" in request:
                    with lock:
                        if request["id"] in jobs: raise ValueError()
                        process = subprocess.Popen(WORKER_COMMAND, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                                   stderr=subprocess.DEVNULL, start_new_session=True)
                        thread = threading.Thread(target=collect, args=(request["id"], process, line))
                        jobs[request["id"]] = (process, thread)
                        thread.start()
                    continue
                response = reply(request, engine)
            except (ValueError, UnicodeError):
                response = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Invalid JSON-RPC message"}}
            write(response)
    finally:
        with lock:
            active = list(jobs.values())
            for process, _ in active:
                if process.poll() is None: process.terminate()
        for _, thread in active: thread.join()
        signal.signal(signal.SIGTERM, previous)


if __name__ == "__main__":
    worker() if sys.argv[1:] == ["--request-worker"] else main()
