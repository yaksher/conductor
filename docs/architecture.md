# Architecture and operations

## Execution model

A `Studio` keeps one `ProjectWindow` and one `ProjectEngine` actor per open checkout. The UI consumes changed transcript items and project snapshots over an async stream. A project owns one local `codex app-server --stdio` subprocess. The server executes turns for multiple threads. All local scheduling stays in the project engine.

| Identity | Lifetime |
| --- | --- |
| Agent ID and hierarchical path | Persistent project identity, stable across models and provider sessions |
| Workspace ID | One managed Git worktree that multiple workers can share |
| Codex thread ID | Resumable for workers and coordinators, in memory for the main conductor and one-shot helpers |
| Assignment ID | A delegated goal that can span multiple turns and nested assignments |
| Run and turn IDs | One local dispatch and the exact provider turn it starts |

The dispatcher reserves capacity before opening a thread. A result is routed to the coordinator that assigned the work, which may differ from the original creator of a reusable worker. An agent waiting on children yields its slot. The conductor keeps an independent slot for steering. Project and manual thread pauses prevent new starts, including scheduled work. A changed worker limit applies to future starts.

An addressed board post and its recipient’s queued message are saved together. A live delivery uses the exact expected turn ID. If the server rejects a stale turn, the queued message becomes an ordinary next-turn request. An internal conductor message uses the same queue without creating a board post.

## Message audiences

The dispatcher classifies a turn from the originating message. User requests, scheduled requests and board messages from the user produce user-facing answers. An accepted user steer also makes the answer user-facing. A rejected steer leaves that turn’s audience unchanged. Continuations inherit the audience. These decisions require no model call.

An explicit user message is a single attributed transcript entry. For peer messages, [Audience.swift](../Sources/ConductorCore/Audience.swift) reads pending reports in sequence order and delivers them as context. Only an acknowledged start or steer advances the saved position. A stale steer leaves the report pending for the next turn. Messages from the conductor itself never steer it. A fresh session excludes reports from before its start.

The journal filters the main transcript and search results before applying page limits. Its partial indexes also cover rows saved before audience tracking. Older final answers remain visible because their originating turns cannot be reliably recovered. Internal messages remain readable in Full Stream and through authorized transcript inspection. The selector is a display preference.

## Codex integration

The [Codex app-server protocol](https://learn.chatgpt.com/docs/app-server) supplies sign-in, account and model information, thread and turn operations, stream events, approvals and dynamic tools. The app uses the experimental tool API. Use a compatible Codex version if the server rejects a field or method.

- [CodexTransport.swift](../Sources/ConductorCore/CodexTransport.swift) discovers the executable in standard installation locations, strips API-key and token overrides, and manages JSON-RPC framing, timeouts and process lifetimes.
- [Provider.swift](../Sources/ConductorCore/Provider.swift) implements `InferenceProvider`. A new provider can implement the same actor protocol and emit typed events. Only Codex is wired to the app. It uses `account/read` and the ChatGPT browser login flow, checks the account before starting turns, and verifies the returned model provider and checkout.
- [Tools.swift](../Sources/ConductorCore/Tools.swift) registers role-specific schemas. [ToolBatch.swift](../Sources/ConductorCore/ToolBatch.swift) preflights tool names and checks every call’s active turn. System prompt text is assembled in [PromptLibrary.swift](../Sources/ConductorCore/PromptLibrary.swift). Changes to a live thread are delivered as a developer message before the next turn.
- [Approval.swift](../Sources/ConductorCore/Approval.swift) and [ApprovalCard.swift](../Sources/ConductorKit/ApprovalCard.swift) translate app-server requests into native prompts. Supported requests include shell commands, file changes, scoped permissions, user questions and MCP elicitation. Unknown or stale requests fail closed. The app does not auto-approve requests that require human review.

The project’s default worker policy is workspace write with network access disabled and on-request approvals. Supervisors and conductor helpers start read-only. Auto-review, granular policies, never-ask and full access are project choices. Changes apply on subsequent turns. Review any proposed session-wide or persistent rule before accepting it.

Worktrees isolate ordinary edits. They are not security boundaries between processes running as the same macOS user. The dispatcher’s role checks control access through the project tools. A shell with sufficient filesystem access can read local data, including the project journal. Avoid untrusted projects and do not put credentials in prompts, tickets, messages or generated demos.

## Main chat continuity

The main conductor uses `thread/start` with `ephemeral: true` and its current dynamic tools. Conductor checks the returned `thread.ephemeral` flag before sending any turn. The live thread supports follow-ups, steering and approvals. It receives no Codex chat title. Older saved main thread IDs are discarded locally, leaving existing Codex chats untouched.

After a restart, disconnect or thread closure, the next turn includes a short text reference from the local journal. [PrivateSession.swift](../Sources/ConductorCore/PrivateSession.swift) selects up to 12 recent user-visible excerpts within 16 KiB. It uses confirmed user inputs, assistant replies and delivered reports. Older projects lack input delivery records, so their earlier user requests remain available only in local history. Internal chatter, command output, attachments and provider state are excluded. **New Codex Session…** starts a clean context and keeps the local transcript.

Ephemeral mode keeps new main chats out of durable Codex thread history. Model inputs, including restored excerpts, still go to Codex and use the signed-in account. The project journal remains on disk.

## Git and local storage

| Data | Location |
| --- | --- |
| Canonical tickets | `<primary checkout>/.conductor/tasks/<ticket-id>.json` |
| Journal and project settings | `~/Library/Application Support/Conductor/Projects/<path-hash>/conductor.sqlite` |
| Managed worktrees | `worktrees/<workspace-id>` under the same project data directory |
| Recent paths and optional default prompts | The app’s macOS preferences |
| Codex credentials and persistent sessions | Managed by the installed Codex client |

Use **Project Settings → Project → Show local project data** to locate the journal. The key is derived from the checkout’s canonical path. Moving the checkout changes that key. Quit Conductor before backing up the project data directory. Preserve linked worktree directories and Git metadata together. Deleting project data can destroy uncommitted worker edits.

[TicketStore](../Sources/ConductorCore/Tickets.swift) checks IDs, references, timestamps and dependency cycles. A save prepares a separate Git index and updates the current checkout’s branch with a ticket-only commit. It checks the prior ref, preserves unrelated staged content and rejects conflicting edits. Automatic ticket commits bypass hooks, filters and signing. They never push. Refresh the tickets view after bringing in external ticket edits.

[GitWorktrees](../Sources/ConductorCore/GitWorktrees.swift) creates `conductor/…` branches from committed HEAD. It attempts copy-on-write cloning for eligible files and falls back to Git materialization. Dirty or untracked files in the main checkout are excluded. External filters, hooks and automatic network downloads are disabled during setup. Repositories using Git LFS or submodules may need additional preparation. Managed checkout removal requires a clean worktree, including ignored and untracked files. It retains the Git branch.

The journal uses SQLite WAL and FTS5 with a single writer lock. Active runs left at shutdown recover paused. Review the repository and queue before resuming to avoid repeating a partially completed action. A storage error stops dispatch. Shell reads use a separate read-only connection. Shell writes use a per-process temporary mailbox with per-agent signatures. A queued shell submission is asynchronous. Use `project_board` for a confirmed post.

## Native UI

Conversation history loads 60 entries at a time. The editor, viewport and ticket outline have separate state. The main actor receives coalesced delta updates. Rendering uses native attributed text, code styling and SwiftMath, with selectable source for unsupported math. Selection works within each text block. The offline HTML preview is a separate WebKit view with a nonpersistent store and a confined resource scheme. It blocks remote resources, fetches, popups, frames, hidden files and link traversal. Keep HTML, scripts, images, fonts and styles under a dedicated demo directory.

## Verification

Run `swift test` and `swift test -c release` on macOS with a graphical session available for AppKit and WebKit. The suite covers native views, scrollbar behavior, prompt changes, delivery races, concurrency, durable queues, batching, Git isolation, approvals, shell transport and preview restrictions. To capture the sample screens, set `CONDUCTOR_CAPTURE_DIR` to a new temporary directory and filter on `KitTests.testNativeWindows`.

The following opt-in tests require a local Codex installation with a ChatGPT account. The first checks the connection. The others consume plan usage in disposable projects. The tests use ephemeral model sessions and a lightweight catalog selection. Set `CONDUCTOR_TEST_MODEL` if your account does not list a matching lightweight model with low effort.

```sh
CONDUCTOR_LIVE_CODEX=1 swift test --filter CodexTransportTests
CONDUCTOR_TEST_CLI="$PWD/dist/Conductor.app/Contents/MacOS/conductorctl" \
  CONDUCTOR_LIVE_TURN=1 swift test --filter LiveCodexTests
CONDUCTOR_LIVE_BATCH=1 swift test --filter LiveOrchestrationTests.testLiveBatchAndSenderIdentity
CONDUCTOR_LIVE_HELPER=1 swift test --filter LiveOrchestrationTests.testLiveConductorHelperCanSpeakDirectly
CONDUCTOR_LIVE_PROJECT=1 swift test --filter LiveOrchestrationTests.testLiveDelegationAndPromptChange
```

These tests do not approve privileged commands, initiate OAuth for a new account, pair mobile devices or publish code.
