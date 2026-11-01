---
name: orchestrate
description: Use Codex as the integrator and existing Claude desktop memberships as finite reviewers or executors. Select exact accounts, compare independent opinions, and carry interrupted work to another verified membership without duplicate writers.
---

# OpenAccs orchestration

Codex owns the objective, context, decisions and final result. Delegate a bounded piece to Claude when another perspective or a separate executor helps. Prefer the user's existing project owner and session. Do not add a monitor, scheduler, sign-in or new environment for this workflow.

## Capabilities and limits

The local tools read OpenAccs memberships, reserve task ownership, verify desktop-card metadata and preserve checkpoints. They **do not launch, send to, stop or restart Claude**. Use the host's supported computer-use tools for actual desktop interaction. If that surface cannot identify the exact PID/window, report the blocker; do not substitute a different account or standalone CLI.

Desktop login and Claude Code CLI login are separate. The plugin does not read, copy or export credentials. A PID proves a profile is open, not that an agent ran. A replicated session card proves stored metadata, not that the session is executing there. Standard speed and stopped/auto-resume state require fresh computer-use readback; tools label these as `caller_observed`.

## Start with one brief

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

## Pick the smallest useful workflow

| Workflow | Finite sequence | Final output |
|---|---|---|
| Discuss | One independent proposal → one clarification if needed → Codex decision | Options, concrete tradeoffs, recommendation |
| Critique | Proposal → critic → author revision | Defects with evidence; revised proposal and unresolved concerns |
| Debate / dispute | Two independent positions → one rebuttal each → Codex synthesis | Agreements, real disagreements, decisive missing evidence |
| Review | Scope and revision → independent checks → integrator triage | Findings by severity with source references; tested vs inferred |
| Implement | One owner → bounded change → independent review | Diff, verification, remaining limitations |

Default to two rounds; never exceed the recorded budget. Stop when the objective is answered, a required source is unavailable, the account is blocked, or remaining disagreements need the user's judgment. Do not force consensus or continue exchanging opinions without new evidence. Codex can reject a reviewer's claim with a concrete reason.

Practical cases:

- **Stoli:** Claude proposes new data sources and tests their usefulness; Codex integrates only the chosen ideas. Distinguish a source's website/catalog from a tested downloadable dataset.
- **Hardware:** independent critique → rebuttal → revision, with the complete input brief available to each reviewer. Do not imply stalled browsing completed.
- **BBF:** adversarial review of the same frozen material; report substantive objections instead of votes.
- **AiGid:** preserve the current session, checkout and defect checkpoint. Stop its old auto-resume before account handoff. A passed baseline need not be rerun until relevant code changes.

## Quota or interruption handoff

1. Capture the last completed action, files changed, worktree/source revision, exact old session, artifacts, unresolved questions and next step with `task_checkpoint`.
2. `task_cancel` only records `stop_required` and keeps the lease. It does not terminate anything. Stop the **exact job** with supported computer use and disable its auto-resume. Inspect and clear any queued or scheduled retries too: an acknowledged stop or unchecked checkbox alone may leave a retry alive. Do not quit or restart the whole profile; it can contain other jobs.
3. Read back that the old job is stopped, auto-resume disabled and all scheduled retries cleared. Capture evidence within five minutes and call `task_release` with its exact account ID and observed session ID plus `stopped:true`, `autoResumeDisabled:true`, and `scheduledRetriesCleared:true` in `stopEvidence`. Its stop verification remains explicitly caller-observed.
4. Refresh accounts, choose a different eligible **membership**, and call `task_resume`. It retains objective, worktree, revision and artifacts. It starts nothing and will not resume while the old lease is held.
5. Continue the existing session through the supported desktop route, verify the new target/settings, observe it, then perform only the unfinished next step. Never overwrite current work with an older copied transcript.

If no account qualifies, preserve the checkpoint and report the exact reason. Do not spend paid API credits, create logins, transfer tokens, or bypass a provider refusal. The model may not be silently downgraded. Reaching a quota reset is not itself evidence that work resumed.

## Recovery

`tasks_list` and `task_status` survive client/app restart. Pass the returned `attempt` as `expectedAttempt` to every mutating task call. A stale cancel, release or observation cannot unlock or overwrite a later executor. Ownership does not expire automatically; an apparently stale task may still have an active external executor. Inspect the exact old session and capture stop evidence before release/resume. Repeating the same `task_prepare` ID and request is idempotent; changing an existing request under the same ID is rejected. A duplicate resume is rejected without starting anything; read status to recover the new attempt.

Result files are hashed at checkpoint. If a result changes afterward, inspect and checkpoint the new version before treating it as reviewed. Report source revision, membership, session, verified settings, result path and any caller-observed verification limits. Keep final communication short and evidence-led.
