# OpenAccs agents

One local CLI for Claude and Codex. Use your selected account, or let OpenAccs choose the best available quota for the requested model. Every result records the exact account used.

## Install

From the repository root:

```sh
codex plugin marketplace add .
codex plugin add openaccs@openaccs-local --json
codex plugin list --marketplace openaccs-local --json
```

Run `python3 scripts/install_cli.py` from the installed plugin directory to install `openaccs-agent` and Claude's `openaccs` skill. Python 3.9+ and the official provider CLIs are required. Existing Codex chats may need a new chat to discover updated MCP tools; the terminal command works immediately.

## Use from either AI

```sh
openaccs-agent accounts --refresh
openaccs-agent select --model claude-opus-5-5
openaccs-agent run --account auto --task review-1 \
  --worktree /absolute/checkout --mode read --model claude-opus-5-5 \
  --prompt-file /absolute/brief.md
openaccs-agent result review-1
```

Omit `--account` or use `--account selected` to keep the current native CLI login. Pass an exact OpenAccs account UUID to pin a membership. `--account auto` chooses once before execution, within the requested provider and supported model/effort. `select` previews that choice without sending a model prompt.

Automatic selection prefers accounts with verified weekly-only limits and at least 10% weekly quota remaining. Next it favors Max/high-capacity accounts with the most five-hour quota, using weekly quota to break ties. Accounts below the weekly reserve lose that priority. Known exhausted model or global limits exclude an account. Missing or stale telemetry never means unlimited; a verified account with unknown quota is a last resort and remains subject to the provider's limits.

Use only accounts that are yours, each for its own purpose. `auto` chooses where a task starts. It is not for carrying a task to another account after a plan's limit stopped it: the providers' terms do not allow using several accounts to get around a limit, so a provider refusal ends the run.

Choose the explicit model and effort from the native catalog returned by `accounts --refresh`. Both providers retain the requested model and effort; the default effort is Max and speed is Standard. `--revision` pins git HEAD; it is inferred when omitted. Prompt input defaults to stdin. The MCP equivalents are `cli_accounts`, `cli_login_plan`, `cli_run`, and `cli_result`; `cli_run.accountId` accepts `selected`, `auto`, or an exact UUID and defaults to `selected`.

- Each Claude membership has a native CLI sign-in selected by a stable `CLAUDE_CONFIG_DIR`. Codex uses its existing `CODEX_HOME` profile.
- Native identity, model, effort and Standard speed are checked before sending work. Claude identity is native profile/status agreement; Codex additionally checks backend account IDs. Missing or conflicting identity blocks the run. A verified Claude login stays usable when its quota endpoint returns no limits: the result labels quota as unknown and the native provider enforces it, without another permission question.
- `login-plan ACCOUNT_UUID` returns the official isolated login command. It never copies credentials or launches a browser. An account available only in a desktop window or parked credential vault may still need CLI sign-in.
- Review mode restricts tools to reading. Write mode uses normal provider permissions. Claude can edit scoped files; unattended shell requests are denied and reported, so the caller runs any remaining validation. Codex uses its native workspace sandbox. Selection happens before dispatch; a running task never silently switches accounts or models.
- Runs have no default time or turn cap. They continue until native completion, cancellation or provider failure. `--timeout SECONDS` and `--max-turns N` add optional limits; omit them or use `0` for no cap. Authentication and setup still have short timeouts. Run the terminal command in the caller's execution session for long work and cancellation. The owned child is stopped and awaited before releasing its lease.
- MCP cancellation or client disconnect stops the owned run. Other requests, including result reads, stay responsive while a task runs.
- Unique task IDs prevent duplicate execution. Results include the provider, exact account, native session, settings, limits and output evidence. Read results after a timeout or interruption before deciding the next step.
- Parallel readers can share a checkout. Writers use separate checkouts or their existing owner's worktree. Leases coordinate this plugin, not arbitrary outside processes.

Claude can call Codex to review an implementation; Codex can call Claude for critique; either can compare independent reviews. Give each task a clear objective and integrate the result yourself. No hidden retries, account rotation after dispatch, or recursive agent chains are started.

## Existing desktop work

The ten `accounts_list` / `task_*` tools remain compatible with existing desktop checkpoints. Those tools reserve, observe and record; they do not launch or stop desktop agents. Do not use CLI execution to take over an active desktop lease. A CLI run is not evidence of a desktop account handoff.

State and artifacts live under `~/Library/Application Support/OpenAccs/Tasks`. No daemon, schedule or monitoring service is installed.

## Verification

```sh
python3 -m unittest discover -s plugins/openaccs/tests -v
```

Also run a real task per connected provider and inspect its exact identity, session and result. Tests alone do not establish a working subscription or provider execution.

Native mechanisms: [Claude account isolation](https://code.claude.com/docs/en/authentication#log-in-with-multiple-accounts), [Codex developer commands](https://learn.chatgpt.com/docs/developer-commands?surface=cli).
