# OpenAccs for Codex

A local native plugin for exact Claude memberships and finite desktop handoffs. Python 3.9+ and a running OpenAccs build with membership-aware JSON status are required.

From the repository root:

```sh
codex plugin marketplace add .
codex plugin add openaccs@openaccs-local --json
codex plugin list --marketplace openaccs-local --json
```

The local marketplace installs the native `.codex-plugin/plugin.json` package. No archive upload, OAuth flow, SDK or service is required. No hook or recurring job is installed.

The `orchestrate` skill supports discussion, critique, debate, review, implementation and quota handoff. The MCP server provides account reads and task preparation, observation, checkpoint, result, cancellation requests, release and resume.

**Execution boundary:** the plugin does not launch or stop Claude. The host performs actual supported desktop actions against the returned exact target. It never infers standalone CLI authentication from a desktop login. It does not claim native completion from an artifact or replicated card. Model/effort card metadata is checked independently; Standard speed and stopped/auto-resume state are recorded as caller-observed computer-use evidence.

Task checkpoints, report artifacts and advisory leases live in `~/Library/Application Support/OpenAccs/Tasks` with owner-only permissions. Read-only reviews save output outside the repository. Leases cover this plugin's tasks, survive crashes, and require explicit release; they do not control unrelated applications or agents. Concurrent readers may share a worktree, while a writer has exclusive ownership over overlapping paths. Every mutation names the expected attempt so a stale retry cannot unlock a new executor. There is no automatic expiry, daemon, monitoring or credential cache.

Run local regression and protocol tests:

```sh
python3 -m unittest discover -s plugins/openaccs/tests -v
```

Install validation must also discover the actual tools/skill in Codex and exercise one finite real task through computer use. Package tests alone are not proof of a live handoff.
