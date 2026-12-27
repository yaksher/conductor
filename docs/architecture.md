# Architecture and operations

## Execution model

The app's `Studio` keeps a `ProjectWindow` with a `ProjectClient` for each open checkout. Clients send requests and receive snapshots, changed transcript items and board posts over local IPC. Disconnecting a client leaves the running project intact while another client or the [background menu](daemons.md) stays connected.

`ConductorHost` owns one `ProjectEngine` actor and one journal writer per open checkout. It schedules work, runs the main conductor through Codex and owns multiplayer state. `ConductorManagement` runs the delegated Codex sessions for workers, coordinators and subagents, handles side chat replies and serves mobile control. The host applies project mutations and routes results to the right thread.

| Identity | Lifetime |
| --- | --- |
| Agent ID and hierarchical path | Persistent project identity, stable across models and provider sessions |
| Workspace ID | One managed Git worktree that multiple workers can share |
| Codex thread ID | Resumable for workers and coordinators, in memory for the main conductor and one-shot helpers |
| Assignment ID | A delegated goal that can span multiple turns and nested assignments |
| Run and turn IDs | One local dispatch and the exact provider turn it starts |

The dispatcher reserves capacity before opening a thread. Workers and coordinators share `maxWorkers`. One-shot helpers from both workers and the conductor share `maxSubagents`. The conductor keeps an independent slot for steering. The dispatcher scans runnable messages oldest first, skipping a full pool so other work can start. Lowering either limit affects future starts. Project and manual thread pauses prevent new starts, including scheduled work.

Each limit accepts 1 through 64 and defaults to four. Global preferences seed only the first open of a project. Older journals retain `maxWorkers` and decode a missing `maxSubagents` as four.

[CapacityAlert.swift](../Sources/ConductorCore/CapacityAlert.swift) compares running workers with the combined number of `todo` and `inProgress` tickets. Connected client workers contribute to coverage. Local workers and coordinators consume the host’s shared slots. A solo project or host with spare capacity waits three seconds for a stable deficit and an idle main queue, then sends a bounded internal prompt through the dispatcher. It lists ready, assigned, in-progress and dependency-gated ticket IDs without copying ticket bodies or posting to the board. The dispatcher rechecks the notice after opening the provider thread. Active turns keep priority.

Within the project session, unchanged work triggers one wake. Editing titles or notes and completing the notice itself do not repeat it. A change in work or dependency readiness can trigger a new notice. Covering demand or filling the worker pool rearms the check. A notification alone never becomes a queued continuation after interruption. If another request successfully steers that turn, normal recovery applies to the request.

Each side chat reply, including a command explanation, calls `ProjectEngine.reserveSubagentSlot(_:)` with a fresh UUID before opening its connection. A full pool leaves the question available for retry and the approval controls usable. Completion, failure or cancellation calls `releaseSubagentSlot(_:)` with the same UUID. Reservations count toward `ProjectSnapshot.liveSubagents` and `activeCount` and stay out of the journal. Releasing a reservation wakes queued helpers.

A result is routed to the coordinator that assigned the work, which may differ from the original creator of a reusable worker. An agent waiting on children yields its slot.

An addressed board post and its recipient’s queued message are saved together. A live delivery uses the exact expected turn ID. If the server rejects a stale turn, the queued message becomes an ordinary next-turn request. An internal conductor message uses the same queue without creating a board post.

## Message audiences

The dispatcher classifies a turn from the originating message. User requests, scheduled requests and board messages from the user produce user-facing answers. An accepted user steer also makes the answer user-facing. A rejected steer leaves that turn’s audience unchanged. Continuations inherit the audience. These decisions require no model call.

An explicit user message is a single attributed transcript entry. For peer messages, [Audience.swift](../Sources/ConductorCore/Audience.swift) reads pending reports in sequence order and delivers them as context. Only an acknowledged start or steer advances the saved position. A stale steer leaves the report pending for the next turn. Messages from the conductor itself never steer it. A fresh session excludes reports from before its start.

The journal filters the main transcript and search results before applying page limits. Its partial indexes also cover rows saved before audience tracking. Older final answers remain visible because their originating turns cannot be reliably recovered. Internal messages remain readable in Full Stream and through authorized transcript inspection. The selector is a display preference.

[PromptContext.swift](../Sources/ConductorCore/PromptContext.swift) compares each section with the last input accepted by the same provider thread. Durable threads save fingerprints of project notes, shared paths, ticket text and applicable dispatch settings. Ephemeral sessions keep those fingerprints in memory. The conductor saves the latest acknowledged peer report sequence independently. Starting a new session clears this record. Resuming a saved thread retains it. A start response or matching turn event confirms delivery, including when completion arrives before the response. A steer advances the record only on acceptance. Every delivery still carries its message, attachments and applicable sender and tag metadata.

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

Reopening the UI while the host is still connected leaves the live thread intact. After a host restart, Codex disconnect or thread closure, the next turn includes a short text reference from the local journal. [PrivateSession.swift](../Sources/ConductorCore/PrivateSession.swift) selects up to 12 recent user-visible excerpts within 16 KiB. It uses confirmed user inputs, assistant replies and delivered reports. Older projects lack input delivery records, so their earlier user requests remain available only in local history. Internal chatter, command output, attachments and provider state are excluded. **New Codex Session…** starts a clean context and keeps the local transcript.

Ephemeral mode keeps new main chats out of durable Codex thread history. Model inputs, including restored excerpts, still go to Codex and use the signed-in account. The project journal remains on disk.

## Side chats

[SideChat.swift](../Sources/ConductorCore/SideChat.swift) keeps separate conversations in memory for the open project. Each chat captures the parent agent, workspace, canonical checkout path and transcript view at creation. A chat opened in For You can read only user-facing conductor messages, including when it requests a specific sequence or the main view later changes to Full Stream. Its model and effort can override the project subagent default, subject to the enabled catalog. Starting from a message includes up to 32 KiB of selected text. [SideAccess.swift](../Sources/ConductorCore/SideAccess.swift) provides on-demand pages of the attached transcript and directory or text file reads during a reply. Reads recheck the parent and workspace. Hidden paths, symlinks, hard-linked files and parent traversal are excluded. **Ask subagent** on a command approval includes the displayed command, reason and working directory. It opens one chat per pending request. Resolving that request stops the reply and discards the chat, even if a later request reuses the same RPC ID.

[SideChatProvider.swift](../Sources/ConductorCore/SideChatProvider.swift) starts a separate local app-server for each reply in an empty temporary directory. It verifies ChatGPT sign-in, ephemeral storage, read-only sandboxing, disabled environment access and disabled built-in tools before sending the question. Only read_chat and read_checkout are registered for the matching thread and turn. Unexpected requests and tool events abort the reply. An incompatible configuration produces an error in the side chat. The approval remains available for a human decision.

Only an active reply reserves capacity. A busy chat offers **Retry** and holds no slot. Reads require the current reply’s reservation and the original checkout directory identity. Renaming another directory over the checkout does not grant access to it. Cancellation, timeout, shutdown and completion stop the dedicated process before releasing capacity. Side chats never enter the dispatch queue, journal, message board or project tools. Hiding the panel keeps the chat in memory. Closing the chat or project discards it.

## Git and local storage

| Data | Location |
| --- | --- |
| Canonical tickets | `<primary checkout>/.conductor/tasks/<ticket-id>.json` |
| Journal and project settings | `~/Library/Application Support/Conductor/Projects/<path-hash>/conductor.sqlite` |
| Managed worktrees | `worktrees/<workspace-id>` under the same project data directory |
| Recent paths and optional default prompts | The app’s macOS preferences |
| Codex credentials and persistent sessions | Managed by the installed Codex client |

Use **Project Settings → Project → Show local project data** to locate the journal. The key is derived from the checkout’s canonical path. Moving the checkout changes that key. Before backing up the project data directory, [stop background operation](daemons.md#stopping-services) and quit Conductor. Wait for the host to exit. Preserve linked worktree directories and Git metadata together. Deleting project data can destroy uncommitted worker edits.

[TicketStore](../Sources/ConductorCore/Tickets.swift) checks IDs, references, timestamps and dependency cycles. A save prepares a separate Git index and updates the current checkout’s branch with a ticket-only commit. It checks the prior ref, preserves unrelated staged content and rejects conflicting edits. Automatic ticket commits bypass hooks, filters and signing. They never push. Refresh the tickets view after bringing in external ticket edits.

[GitWorktrees](../Sources/ConductorCore/GitWorktrees.swift) creates `conductor/…` branches from committed HEAD. It attempts copy-on-write cloning for eligible files and falls back to Git materialization. Dirty or untracked files in the main checkout are excluded. External filters, hooks and automatic network downloads are disabled during setup. Repositories using Git LFS or submodules may need additional preparation. Managed checkout removal requires a clean worktree, including ignored and untracked files. It retains the Git branch.

The local service clock checks completed worktrees at startup and about once a minute. Automatic cleanup runs only in solo mode with the project on `main` and no pending multiplayer jobs or results. Checkouts belonging to a multiplayer session stay intact after leaving. Each local worker in a shared checkout must have at least one assigned ticket and all must be done. The scan reads the ticket store without changing queues. It checks all occupants, including helpers, for work, pauses, failures, approvals and enabled schedules. Active side replies and detached checkout reads hold the workspace until they finish, even after cancellation.

The engine checks ownership, Git operation markers, ancestry and cleanliness off the dispatcher first. Before removing a candidate it rechecks tickets, activity and Git state without yielding the project actor. Git removes only the registered checkout without force. Conductor releases idle provider threads and retains the agents’ transcript history.

The journal uses SQLite WAL and FTS5 with a single writer lock. Active runs left at shutdown recover paused. Review the repository and queue before resuming to avoid repeating a partially completed action. A storage error stops dispatch. Shell reads use a separate read-only connection. Shell writes use a per-process temporary mailbox with per-agent signatures. A queued shell submission is asynchronous. Use `project_board` for a confirmed post.

## Native UI

Conversation history loads 60 entries at a time. The editor, viewport and ticket outline have separate state. The main actor receives coalesced delta updates. Rendering uses native attributed text, code styling and SwiftMath, with selectable source for unsupported math. Selection works within each text block. The offline HTML preview is a separate WebKit view with a nonpersistent store and a confined resource scheme. It blocks remote resources, fetches, popups, frames, hidden files and link traversal. Keep HTML, scripts, images, fonts and styles under a dedicated demo directory.

## Verification

Use the [bundled lifecycle test](daemons.md#verification) to check IPC and shutdown. Run `swift test` and `swift test -c release` on macOS with a graphical session available for AppKit and WebKit. The suite covers native views, scrollbar behavior, prompt changes, delivery races, concurrency, durable queues, batching, Git isolation, approvals, shell transport and preview restrictions. To capture the sample screens, set `CONDUCTOR_CAPTURE_DIR` to a new temporary directory and filter on `KitTests.testNativeWindows`.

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
