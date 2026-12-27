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
| `project_memory` | `read` shared instructions, paths and notes. Long-lived agents can `append` notes. Only the user can edit the prompt library and standing instructions. |
| `project_batch` | Combine 1–16 calls available to this agent. Batches cannot be nested. |

Both message tools take a single `text` argument up to 128 KiB. Use the internal route to request a decision from the conductor. Use the user route for a finding or question the person should see immediately. The dispatcher adds the sender’s identity and model. A normal worker result goes to its assigning agent automatically. If the conductor needs to address the user when responding to an agent, it uses `project_message_user`.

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

Dispatch returns when the new or reused thread has accepted its assignment. The child’s answer comes back to the assigning agent asynchronously. End a turn while waiting to free capacity. Avoid loops that repeatedly check status.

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
