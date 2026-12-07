#!/usr/bin/env python3
"""The same account-bound operations for any agent with a terminal."""
import argparse
import json
from pathlib import Path
import subprocess
import sys

from cli_runtime import CLIEngine
from runtime import TaskError


def parser():
    root = argparse.ArgumentParser(prog="openaccs-agent", description="Run Claude or Codex with your selected account or the best available quota.")
    commands = root.add_subparsers(dest="command", required=True)
    accounts = commands.add_parser("accounts", help="List saved accounts and CLI readiness")
    accounts.add_argument("--refresh", action="store_true", help="Verify native CLI identity and limits without a model prompt")
    login = commands.add_parser("login-plan", help="Get the official isolated sign-in command for one account")
    login.add_argument("account_id")
    result = commands.add_parser("result", help="Read a recorded run; does not repeat it")
    result.add_argument("task_id")
    selection = commands.add_parser("select", help="Preview account selection without sending a model prompt")
    selection.add_argument("--account", default="auto", help="auto (default), selected, or exact OpenAccs account UUID")
    selection.add_argument("--model", required=True)
    selection.add_argument("--effort", choices=["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"], default="max")
    run = commands.add_parser("run", help="Run a task until completion; prompt is read from stdin or a file")
    run.add_argument("--account", default="selected", help="selected (default), auto for best available quota, or exact OpenAccs account UUID")
    run.add_argument("--task", required=True, help="Unique task name; prevents accidental duplicate execution")
    run.add_argument("--worktree", type=Path, default=Path.cwd())
    run.add_argument("--revision", help="Expected git HEAD; inferred in a git checkout")
    run.add_argument("--mode", choices=["read", "write"], default="read")
    run.add_argument("--model", required=True)
    run.add_argument("--effort", choices=["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"], default="max")
    run.add_argument("--speed", choices=["standard"], default="standard")
    run.add_argument("--timeout", type=int, default=0, help="Optional time limit in seconds; 0 (default) runs until completion")
    run.add_argument("--max-turns", type=int, default=0, help="Optional Claude turn limit; 0 (default) imposes no turn cap")
    run.add_argument("--prompt-file", default="-", help="UTF-8 file, or - for stdin")
    return root


def dispatch(args, engine):
    if args.command == "accounts":
        return engine.accounts(refresh=args.refresh)
    if args.command == "login-plan":
        return engine.login_plan(args.account_id)
    if args.command == "result":
        return engine.result(args.task_id)
    if args.command == "select":
        return engine.select(args.model, effort=args.effort, account_id=args.account)
    worktree = args.worktree.expanduser().resolve()
    revision = args.revision
    if not revision:
        checked = subprocess.run(["git", "-C", str(worktree), "rev-parse", "HEAD"], capture_output=True, text=True, timeout=5)
        if checked.returncode:
            raise TaskError("Pass --revision for a directory outside git")
        revision = checked.stdout.strip()
    if args.prompt_file == "-":
        prompt = sys.stdin.read(65537)
    else:
        with open(args.prompt_file, encoding="utf-8") as stream:
            prompt = stream.read(65537)
    return engine.run({"accountId": args.account, "taskId": args.task, "worktree": str(worktree),
                       "sourceRevision": revision, "prompt": prompt, "mode": args.mode,
                       "model": args.model, "effort": args.effort, "speed": args.speed,
                       "timeoutSeconds": args.timeout, "maxTurns": args.max_turns})


def main():
    args = parser().parse_args()
    try:
        result = dispatch(args, CLIEngine())
        print(json.dumps(result, ensure_ascii=False, indent=2))
        if result.get("state") == "interrupted":
            return 130
        return 1 if "state" in result and result["state"] != "completed" else 0
    except (TaskError, OSError, ValueError, subprocess.SubprocessError) as exc:
        print(json.dumps({"error": str(exc)}, ensure_ascii=False))
        return 1
    except KeyboardInterrupt:
        print(json.dumps({"error": "Run interrupted; inspect its recorded result before retrying."}))
        return 130


if __name__ == "__main__":
    sys.exit(main())
