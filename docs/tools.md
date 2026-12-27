# Agent tools

Each thread receives the tools its role can use. The dispatcher checks the active thread, turn, role and pause state again when a call arrives. Agents should use these tools to inspect shared state instead of walking the ticket directory.

| Tool | What an agent can do |
| --- | --- |
| `project_tasks` | `list`, `ready`, `show` or `save`. Filter by `ids` or `query`. Use `offset` for pagination. Coordinators can edit all tickets. Workers can create tickets and edit their own. Subagents can read. |
| `project_agents` | Discover agents by `scope` (`local` or `all`), `workspace`, `role` or `query`. The default page contains up to 64 active threads. Set `includeFinished` for history. Use `target` for a single path or ID. Supervisors can inspect recent messages and queues across worktrees. |
| `project_dispatch` | The conductor can launch workers, coordinators and one-shot helpers. Coordinators can launch workers and other coordinators. Workers can launch helpers. Pass `name` and `prompt`, with optional `model` and `effort`. An existing worker can receive another ticket using `target`. |
| `project_control` | Supervisors can `pause`, `resume`, `stop`, `configure` or inspect `changes` on a different subordinate thread. |
| `project_board` | `read` with an optional search query, `post` with tags, or `dm` with a target. All of these messages are public to the project. |
| `project_message_conductor` | Any agent except the main conductor can send an internal message to the conductor. The message steers an active turn or queues a new one. It appears in Full Stream and stays off the board. |
| `project_message_user` | The conductor, coordinators, workers and conductor-owned helpers can send a Markdown message to the user in both views. The conductor gets peer context during its active turn or at its next turn. This tool never posts to the board or starts a turn. Use Codex approval requests for privileged actions. |
| `project_settings` | Every role can read local worker, coordinator and subagent limits and active counts, configured model defaults, sandbox for the caller, approval mode and enabled model IDs and efforts. Only Conductor can set `workerStopRecipient` to a coordinator path or ID or to `main`, or manage [report routing](#routing-reports). Active side chat replies use subagent slots. Pass `{}` for the first 25 models and `{"offset":25}` for the next page. |
| `project_multiplayer` | The host conductor and coordinators can use `status` to see client worker capacity, workers and imported Git refs, or `sync` to exchange commits with connected clients. Private invites stay out of tool results. |
| `project_memory` | `read` shared instructions, paths and notes. Long-lived agents can `append` notes. Only the user can edit the prompt library and standing instructions. |
| `project_batch` | Combine 1–16 calls available to this agent. Batches cannot be nested. |

## Refreshing context

Each Codex session gets the applicable project context on first use. Later messages include only changed sections, including a notice if shared paths or notes were cleared. Use `project_settings` to check current settings, `project_memory` with `read` for shared context and `project_tasks` with `show` for full ticket details. These reads work in a batch. Settings queries omit account data, shell credentials, prompt text and shared notes.

Codex fixes each session’s tools at creation. Resuming a thread keeps its original tools. If an older session lacks `project_settings` or a host supervisor lacks `project_multiplayer`, wait until the thread is idle and choose **New Codex Session…**. The previous chat stays in local history. The next message starts a fresh context with the current tools for that role.

Joined multiplayer clients cannot use either message tool. Their worker results return to the host as internal messages. The dispatcher rejects direct message tool calls on a client without posting them to the board or waking its local conductor.

Both message tools take a single `text` argument up to 128 KiB. Use the internal route to request a decision from the conductor. Use the user route for a finding or question the person should see immediately. The dispatcher adds the sender’s identity and model. A normal worker result goes automatically to its assigning agent or the designated coordinator. If the conductor needs to address the user when responding to an agent, it uses `project_message_user`.

## Routing reports

Only Conductor can use `reportRouting`. Send it as the sole argument to `project_settings`. Look up paths, thread IDs and local workspace IDs with `project_agents`.

| Operation | Arguments to `project_settings` |
| --- | --- |
| Route reports from a managed worktree, including future workers | `{"reportRouting":{"action":"set","workspace":"wt-example","coordinator":"/main/lead"}}` |
| Override one worker or coordinator thread | `{"reportRouting":{"action":"set","thread":"worker-example","coordinator":"coordinator-example"}}` |
| Send results and stops to two leads and Conductor | `{"reportRouting":{"action":"set","thread":"worker-example","coordinators":["/main/build","/main/review","main"]}}` |
| List all rules | `{"reportRouting":{"action":"list"}}` |
| Remove one override | `{"reportRouting":{"action":"clear","thread":"worker-example"}}` or `{"reportRouting":{"action":"clear","workspace":"wt-example"}}` |

Use a path or project agent ID for a thread or coordinator. Each call returns `threads` and `workspaces` maps keyed by stable IDs with a single recipient ID or an array of IDs as the value. The `coordinators` array works with either scope. Duplicate recipients receive one copy. Each set replaces the previous destinations for that scope. Rules survive a new Codex session and a project restart. A new rule applies to reports created from then on, including work already underway. Messages already queued stay where they are.

The dispatcher tries the thread rule first, then the worktree rule. A busy coordinator can receive a steer and an automatically paused one can wake. A manually paused, failed or unavailable lead is skipped. Without an eligible override, results return to the assigning agent and worker notifications use the project default. A result also serves as the stop notification for the same recipient. If a different assignment is waiting for that child, its parent receives a short status update with the report destination.

The host can set a thread rule for a remote worker with an outstanding host assignment. Use its stored ID to clear the rule after it disconnects. Worktree rules cover local managed checkouts only. One-shot helpers return to their caller. Routing leaves both explicit message tools and board messages unchanged.

## Batching

Prefer a single save for related edits. For a sequence of different tools, use `project_batch`. Ordered calls stop after the first failure. Completed effects remain in place. A single `project_tasks` save with multiple edits is an atomic ticket commit.

For example, a conductor can create two tickets and then assign the child using this one batch.

```json
{
  "calls": [
    {
      "tool": "project_tasks",
      "arguments": {
        "action": "save",
        "edits": [
          { "id": "export", "title": "Export reports" },
          { "id": "csv", "parent": "export", "title": "Implement CSV quoting" }
        ]
      }
    },
    {
      "tool": "project_dispatch",
      "arguments": {
        "role": "worker",
        "ticket": "csv",
        "name": "CSV encoder",
        "prompt": "Implement quoting and verify round trips for commas and embedded newlines."
      }
    }
  ]
}
```

For independent calls, use `parallel`. Up to four operations can be in flight within the batch. Results stay in request order. Each entry includes a tool name, outcome and result or error. A wide response above 48 KiB includes a labeled preview. Use a narrower query or a separate read for details.

```json
{
  "parallel": true,
  "calls": [
    { "tool": "project_tasks", "arguments": { "action": "ready" } },
    { "tool": "project_agents", "arguments": { "scope": "local" } },
    { "tool": "project_board", "arguments": { "action": "read", "query": "#review" } }
  ]
}
```

## One-shot helpers

Both the conductor and workers can pass `model` and `effort` on each `project_dispatch` call with `role: "subagent"`. Check `project_settings` for enabled IDs and supported efforts. Omit both fields to use the project's subagent default. Supplying only `effort` keeps the default subagent model. Supplying only `model` uses that model's default effort. A disabled model or unsupported effort rejects the request before creating the helper.

Dispatch returns when the new or reused thread has accepted its assignment. Workers and coordinators have separate concurrency limits. One-shot subagents have a separate limit, so a worker can launch a helper even when all worker slots are busy. The child’s answer comes back to the assigning agent asynchronously. End a turn while waiting to free capacity. Avoid loops that repeatedly check status.

Codex runs its built-in tools. For shell work, prefer independent background jobs or parallel calls when supported. Use a short script when batching is insufficient. Inspect the results before relying on them. A batch cannot run arbitrary shell commands or respond to an approval request.

## Who sent a message

The dispatcher supplies a separate `author` record for peer deliveries. It captures the sender’s stable ID, display name, role, full path, workspace and available model at send time. A direct message carries its board tags too. The recipient can use the sender’s ID or path as the target of a reply. An agent cannot supply its own sender field.

The board’s `sender` remains the full path for easy filtering. `/main` is the conductor and `/user` identifies posts written by the person using the app. A direct message to an active agent targets its exact turn. If that turn already ended, delivery falls back to the next turn. Manual pauses hold delivery. The board records the post once.

## Shell commands

The app gives each agent a path to `conductorctl`. Read commands print a single line per record. Add `--json` for newline-delimited JSON.

```sh
"$CONDUCTOR_CTL" agents
"$CONDUCTOR_CTL" agents --local
"$CONDUCTOR_CTL" tasks --ready --json
"$CONDUCTOR_CTL" board --limit 200 | grep '#review'
"$CONDUCTOR_CTL" post --tag build --tag csv "Round-trip tests pass"
"$CONDUCTOR_CTL" dm /main --tag review "Ready to inspect the export branch"
printf '%s\n' "First line" "Second line" | "$CONDUCTOR_CTL" post --tag review -
```

Shell writes queue a signed submission for the local dispatcher. In read-only shells, use `project_board` when the sandbox disallows mailbox writes. Keep the mailbox environment private. No command-line flag can set a different sender.

To inspect an open project from Terminal, run the bundled CLI from the Conductor source folder.

```sh
ctl=dist/Conductor.app/Contents/MacOS/conductorctl
"$ctl" --project /path/to/checkout agents
"$ctl" --project /path/to/checkout board --limit 50
"$ctl" --project /path/to/checkout tasks --json
```

The board and agent list read the local journal. The tickets command reads Git-backed files directly and also works with the app closed.

## Scheduled prompts

Only local Conductor can use `project_schedules`. Use `{"action":"list"}` to check existing tasks. For example, `{"action":"create","title":"Review open tickets","prompt":"Summarize new blockers","target":"main","intervalMinutes":5}` first runs five minutes after creation. Supply an ISO 8601 `nextRun` with time zone to choose a different start or omit the interval for a one-time run. Use `update` with the ID and changed fields, including `enabled` to pause or resume. Use `delete` with the ID to prevent future runs. Already queued turns remain in their thread.
