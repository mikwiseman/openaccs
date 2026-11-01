#!/usr/bin/env python3
"""Native local MCP over newline-delimited stdio; all stdout is protocol."""
import json
import sys
from runtime import Runtime, TaskError, accounts_from_cli, gate, MAX_RECORD

TEXT = {"type": "string"}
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
    if kind == "integer" and not spec.get("minimum", -1e9) <= value <= spec.get("maximum", 1e9): raise TaskError("Numeric argument out of range")
    if kind == "string" and len(value) > 65536: raise TaskError("Text argument too long")


def call(name, args, engine):
    definition = next((item for item in TOOLS if item["name"] == name), None)
    if not definition: raise TaskError("Unknown tool")
    validate(args, definition["inputSchema"])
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
        result = {"protocolVersion": "2024-11-05", "capabilities": {"tools": {}}, "serverInfo": {"name": "openaccs", "version": "0.1.2"},
                  "instructions": "Desktop handoff tools do not launch or stop agents. Missing identity, quota or settings proof is a blocker. Keep existing job ownership."}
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


def main():
    engine = Runtime()
    while True:
        line = sys.stdin.buffer.readline(MAX_RECORD + 1)
        if not line: return
        if len(line) > MAX_RECORD: return  # bounded protocol; never consume unlimited malformed input
        try:
            request = json.loads(line)
            if not isinstance(request, dict) or request.get("jsonrpc") != "2.0": raise ValueError()
            response = reply(request, engine)
        except (ValueError, UnicodeError):
            response = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Invalid JSON-RPC message"}}
        if response is not None:
            sys.stdout.write(json.dumps(response, ensure_ascii=False) + "\n"); sys.stdout.flush()


if __name__ == "__main__": main()
