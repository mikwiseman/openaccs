---
name: orchestrate
description: Run Claude or Codex with the selected CLI account or the best available quota. Let tasks finish without a default time or turn cap and collect results tied to the exact account. Either AI can call the other through openaccs-agent or the OpenAccs MCP tools.
---

# OpenAccs orchestration

The calling AI owns the objective, decisions and final result. Delegate clearly scoped work to another authenticated Claude or Codex CLI account. Prefer existing project owners. Do not duplicate an active task or add a monitor.

## CLI first

If this chat's MCP connection is unavailable or still has the old tool schema, use `openaccs-agent` in the terminal immediately. It uses the same account checks; a plugin reload is not a prerequisite for authorized work.

Use `cli_run` with `accountId:"selected"` (the default), `accountId:"auto"`, or an exact saved account UUID. `selected` keeps the current native CLI login; an exact UUID pins the requested membership. Use `auto` when the user asks for the best available quota. Account selection never changes the requested provider, model or effort. `cli_accounts(refresh:true)` shows native sign-in, model catalogs and quota status. `cli_login_plan` explains an unavailable sign-in; `cli_result` reads an existing run without executing it again. Desktop window selection is separate from CLI execution.

The same operations are available to either agent in a terminal:

```sh
openaccs-agent accounts --refresh
openaccs-agent select --model claude-opus-5-5
openaccs-agent login-plan ACCOUNT_UUID
openaccs-agent run --account auto --task unique-review \
  --worktree /absolute/checkout --mode read --model claude-opus-5-5 \
  --effort max --speed standard --prompt-file /absolute/brief.md
openaccs-agent result unique-review
```

Choose an explicit model and supported effort from `cli_accounts(refresh:true)` / `accounts --refresh` for either provider. Availability belongs to that account; desktop model names may be unavailable in its CLI. Preserve the requested model and effort; do not fall back silently. Effort defaults to Max and speed is Standard. The optional `--revision` pins the expected HEAD; the terminal command reads HEAD when omitted. Use a unique task name for each deliberate run. A repeated name must not create a duplicate executor.

Each account uses its own native CLI configuration and subscription login. No desktop cookies, token exports, copied credentials, API keys, or shared-auth swaps. A desktop login is not a CLI login. Native initialization must verify the requested account, model, effort and Standard speed before any task prompt. Cached identity is labelled as such; do not call it independent server verification. Missing or conflicting identity blocks execution.

**Missing quota telemetry does not require permission to run through a verified Claude CLI login.** Run the authorized task and let the native provider enforce its limits. Record quota as unknown; never describe it as zero, unlimited, or verified available. A known exhausted relevant limit still blocks execution. A quota failure must not be treated as an authentication failure.

Automatic selection uses fresh measurements: weekly-only accounts with at least 10% weekly remaining first, then Max/high-capacity accounts by five-hour quota remaining, with weekly quota as a tie-break. Below the weekly reserve, an account loses that priority. Relevant model limits constrain selection too. Verified accounts with unknown or stale quota rank last. If all eligible accounts have unknown quota, the selected native CLI account is preferred. `openaccs-agent select --model MODEL` previews the account and selection reason without sending a prompt.

Use only accounts that are yours, each for its own purpose. `auto` chooses where a task starts. It is not for carrying a task to another account after a plan's limit stopped it: the providers' terms do not allow using several accounts to get around a limit, so a provider refusal ends the run.

Runs have no default deadline or turn cap. Omit `timeoutSeconds` and `maxTurns`, or use `0`; set positive limits only when the user requests them. The terminal equivalents are optional `--timeout SECONDS` and `--max-turns N`. Authentication and setup retain short timeouts, then work continues until native completion, cancellation or provider failure. For long work, run the CLI in the caller's terminal execution session and follow it through completion; the caller can interrupt that exact process. MCP cancellation or client disconnect also stops the owned run; status requests remain responsive during execution. The runner waits for its child to exit before releasing ownership. There is no hidden retry or account rotation after dispatch. If interrupted or refused by the provider, inspect the recorded result and preserve the checkpoint before deciding how to continue. `cli_result` returns the recorded account, settings, session, outcome and output evidence. A successful process exit is not proof a requested product change is correct: inspect the result and run the relevant checks.

Use `read` for review or research; `write` only for authorized implementation. Write tasks must use an unowned checkout or their existing owner's checkout with permission. The plugin's ownership checks cover its own tasks; coordinate external writers separately. Do not overwrite desktop lifecycle records or migrate a running desktop session into CLI. Different-account continuation passes the accepted checkpoint as context after the old run has ended; it does not copy session files.

Useful patterns: Claude critiques a Codex diff; Codex checks Claude's implementation; independent accounts review the same frozen brief; one agent implements in a separate checkout and the caller integrates. Keep each delegation within its objective and don't ask children to recursively delegate.

## Existing desktop tasks

The following legacy tools preserve already-owned desktop work. Use them only when that task's existing owner continues through the desktop. Their stricter desktop quota and window-evidence requirements apply only to `accounts_list` / `task_*`; do not apply them to `cli_run` or request extra permission for a verified CLI login with unknown quota.

### Desktop capabilities and limits

The desktop lifecycle tools read OpenAccs memberships, reserve task ownership, verify desktop-card metadata and preserve checkpoints. They **do not launch, send to, stop or restart Claude**. Use the host's supported computer-use tools for actual desktop interaction. If that surface cannot identify the exact PID/window, report the blocker; do not substitute a different account or standalone CLI.

Desktop login and Claude Code CLI login are separate. These desktop task tools do not copy or export credentials. A PID proves a profile is open, not that an agent ran. A replicated session card proves stored metadata, not that the session is executing there. Standard speed and stopped/auto-resume state require fresh computer-use readback; tools label these as `caller_observed`.

### Start with one brief

Record: objective, allowed scope, sources/source revision, exact worktree, expected output, owner, account and organization, model/effort/speed, round budget, disposition. Keep the task's source list in the brief or checkpoint artifact. A review grants no repository writes. A draft grants no send, publish or deployment permission.

For an already owned task, coordinate with its existing owner before touching its session. If another agent is writing the worktree, use that owner or an isolated checkout. Local leases coordinate this plugin's tasks only; they cannot discover or stop every external writer.

1. Call `accounts_list` with `refresh:true`. Use exact saved row UUID and membership account+organization IDs. Never route by a label, email alone, row number, `best`, or a shared bundle ID.
2. Require a successful quota measurement no older than five minutes. Global five-hour and weekly limits and the relevant Fable window must be positive. Missing, failed or stale measurements are unavailable, not zero and not approval to run.
3. Require the intended membership to be selected in that desktop profile. If it is not, select it using exact-window computer use and refresh/read back. Team and Personal can share one login and PID while consuming different quotas.
4. `task_prepare` requires an explicit bounded objective, worktree, source revision, mode, one to four rounds, `model:"claude-fable-5-1"`, `effort:"max"`, and `speed:"standard"`. Its `needs_desktop_execution` response reserves ownership but starts nothing.
5. Use the host-authorized computer-use surface and returned PID/window IDs to reach the exact app. Do not pick the first app named Claude. If ordinary computer use cannot distinguish instances, stay blocked unless the user explicitly authorized an alternate controller. With explicit SwiftEye authorization, focus the exact window ID, then verify its accessibility/account/model readback; PID focus alone is not reliable. A safely identifiable default Claude window can use its normal membership selector through the standard controller. Read back the selected membership, Fable 5.1, Max effort and Standard speed. **Ultracode is not speed.** Do not silently change model, effort or permissions. If these settings are unavailable, leave the task blocked.
6. Open the existing session or prepare an empty session **without submitting the task prompt**. Capture its actual settings/session readback in a local artifact. Call `task_observe` with the exact `local_<UUID>` session ID and that artifact. It binds the session lease and checks native worktree/model/effort metadata; speed remains caller-observed. If the host cannot prepare an identifiable session before sending work, stop at this boundary instead of launching an unverified task. Never infer execution from card presence.
7. Only after successful observation, submit the authorized finite brief to that exact session. For independent review, give each reviewer the same brief and sources without the other's conclusion. If tools stall, provide the complete authorized brief inline and label the result a review of supplied material, not a fresh repository inspection.
8. Read the actual answer from the exact session. Save report artifacts in the returned `outputDirectory` (outside the repository), then call `task_checkpoint` with their paths, completed round and disposition. Only an `implement` task with `mode:write` may also attach files inside its writable worktree. `task_result` verifies artifact hashes. Neither tool proves native completion by itself; cite actual session readback when reporting completion.

Do not send prompts to other users or channels. Project artifacts and local desktop prompts stay within the user's authorized task. Avoid including secrets in briefs, checkpoints or result files.

### Pick the smallest useful workflow

| Workflow | Finite sequence | Final output |
|---|---|---|
| Discuss | One independent proposal → one clarification if needed → Codex decision | Options, concrete tradeoffs, recommendation |
| Critique | Proposal → critic → author revision | Defects with evidence; revised proposal and unresolved concerns |
| Debate / dispute | Two independent positions → one rebuttal each → Codex synthesis | Agreements, real disagreements, decisive missing evidence |
| Review | Scope and revision → independent checks → integrator triage | Findings by severity with source references; tested vs inferred |
| Implement | One owner → bounded change → independent review | Diff, verification, remaining limitations |

Default to two rounds; never exceed the recorded budget. Stop when the objective is answered, a required source is unavailable, the account is blocked, or remaining disagreements need the user's judgment. Do not force consensus or continue exchanging opinions without new evidence. Codex can reject a reviewer's claim with a concrete reason.

Practical cases:

- **Data research:** Claude proposes new data sources and tests their usefulness; Codex integrates only the chosen ideas. Distinguish a source's website/catalog from a tested downloadable dataset.
- **Hardware:** independent critique → rebuttal → revision, with the complete input brief available to each reviewer. Do not imply stalled browsing completed.
- **Proposal review:** adversarial review of the same frozen material; report substantive objections instead of votes.
- **Debugging:** preserve the current session, checkout and defect checkpoint. Stop its old auto-resume before account handoff. A passed baseline need not be rerun until relevant code changes.

### Quota or interruption handoff

1. Capture the last completed action, files changed, worktree/source revision, exact old session, artifacts, unresolved questions and next step with `task_checkpoint`.
2. `task_cancel` only records `stop_required` and keeps the lease. It does not terminate anything. Stop the **exact job** with supported computer use and disable its auto-resume. Inspect and clear any queued or scheduled retries too: an acknowledged stop or unchecked checkbox alone may leave a retry alive. Do not quit or restart the whole profile; it can contain other jobs.
3. Read back that the old job is stopped, auto-resume disabled and all scheduled retries cleared. Capture evidence within five minutes and call `task_release` with its exact account ID and observed session ID plus `stopped:true`, `autoResumeDisabled:true`, and `scheduledRetriesCleared:true` in `stopEvidence`. Its stop verification remains explicitly caller-observed.
4. Refresh accounts, choose a different eligible **membership**, and call `task_resume`. It retains objective, worktree, revision and artifacts. It starts nothing and will not resume while the old lease is held.
5. Continue the existing session through the supported desktop route, verify the new target/settings, observe it, then perform only the unfinished next step. Never overwrite current work with an older copied transcript.

If no account qualifies, preserve the checkpoint and report the exact reason. Do not spend paid API credits, create logins, transfer tokens, or bypass a provider refusal. The model may not be silently downgraded. Reaching a quota reset is not itself evidence that work resumed.

### Recovery

`tasks_list` and `task_status` survive client/app restart. Pass the returned `attempt` as `expectedAttempt` to every mutating task call. A stale cancel, release or observation cannot unlock or overwrite a later executor. Ownership does not expire automatically; an apparently stale task may still have an active external executor. Inspect the exact old session and capture stop evidence before release/resume. Repeating the same `task_prepare` ID and request is idempotent; changing an existing request under the same ID is rejected. A duplicate resume is rejected without starting anything; read status to recover the new attempt.

Result files are hashed at checkpoint. If a result changes afterward, inspect and checkpoint the new version before treating it as reviewed. Report source revision, membership, session, verified settings, result path and any caller-observed verification limits. Keep final communication short and evidence-led.
