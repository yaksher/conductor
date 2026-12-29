# Conductor

A native Mac workspace for running a team of local Codex threads. Talk to the conductor, check the resulting tickets and steer individual workers without leaving the project.

![A coordinator and a one-shot reviewer replying in the conductor chat](docs/images/reports.png)

*The screenshots show the native app with a sample project named Orbit.*

## Get started

1. Open [Conductor.app](dist/Conductor.app) on the Mac that built it. To build from source, run the commands below.
2. Choose **File → Open Project…** (⌘O) for an existing folder, or **New Project…** (⇧⌘N) to create one. Conductor asks before initializing Git or making a first commit. In a regular folder, use **Choose files to include…** to give workers a starting snapshot. The default first commit is empty. Configure a Git name and email for local commits.
3. Check the account in the lower left. Sign in with ChatGPT if asked. Codex handles the browser login and credentials. Conductor requires a ChatGPT session and requests the OpenAI provider. It refuses API-key sessions.
4. Open **Project Settings** (⌘,) to choose concurrency limits, model defaults, role prompts and worker permissions. Workers, coordinators and one-shot subagents each have an independent limit of four concurrent turns by default. The conductor always has its own slot. **Global Settings** controls appearance and the starting limits for new projects.
5. Start in **Conductor** (⌘1). Try a request like the one below.

> Plan CSV export for this app. Write parent and child tickets with acceptance criteria. Use one worker for the encoder and another for the UI. Have a read-only subagent review edge cases and report directly here. Show me the diffs and test results before integration.

**Ticket edits make local Git commits automatically** under `.conductor/tasks/` on the primary checkout’s current branch. Each ticket has its own JSON file. Keep secrets out of tickets, assignments, shared notes, board messages and prompts. Model calls use your ChatGPT account allowance. Local execution still sends model inputs and tool results to Codex.

Use the project picker’s **Remove from Projects** submenu to hide a folder from the list and Open Recent. Running work and the current view stay open. Use **Open Project** to add it back.

Type **@** in a local agent chat or side chat to find files, folders, tickets and threads. Use arrows and Return or Tab to insert a reference, or Escape to dismiss. Paths are relative to that thread’s checkout. Select the lightning button on supported models to request Fast mode for future turns. Fast mode may use more credits.

In Project Settings, choose **Schedules → Add schedule → Repeat → Every few minutes** to enter a whole-minute interval. You can also ask Conductor to create, list, update or delete scheduled prompts. Missed runs are combined when the project resumes.

Conductor reuses the Codex project whose roots include the primary folder, creating one named after the folder if needed. Worker checkouts stay separate. Project membership is visible while threads are live. Conductor uses ephemeral Codex sessions for every role. It keeps local transcripts and restores [recent excerpts](docs/architecture.md#main-chat-continuity) when a new session is needed. Previously saved Codex chats remain untouched.

## Models

In **Project Settings → Project → Available models**, choose which models appear in that project’s composer, dispatch, and default-model pickers. The list shows every model returned by your Codex account. Automatic settings enable all Astra models, the newest version in each other recognized family, and models from unrecognized families. You can enable an older model or turn off any model as long as one stays enabled.

Choose **Reset to automatic** to clear the project’s overrides, then **Save changes** to apply the result. If a saved worker or subagent default becomes unavailable, it returns to its fallback. You can choose a replacement default on the same settings page before saving.

## Project widgets

Ask Conductor to create a widget, for example “Add a checkmark button called Ready that lists ready tickets.” The project's buttons appear to the right of agent chat. Drag the divider to snap the strip closed, show icons, or show icons and names. The layout menu restores automatic sizing.

For a local app build, open the project picker and choose **Project Widgets → Add Install App Widget**. Drag an app card from the conversation, a file from the inspector, or a Finder item onto the button. Review the source and destination before running it. The widget installs the specific signed bundle you provide into `/Applications`. It does not choose a build by date. The output lists the backup location when an existing copy is replaced.

Widgets run zsh with your Mac permissions and can control this project. Review scripts before trusting them. Right-click a button to review its script, choose an input file, or remove it. See [widget scripting and permissions](docs/tools.md#project-widgets).

## Account usage

Ask Conductor “How much usage is left?” or “Notify me when we reach 10% remaining.” You can also list or cancel pending [usage reminders](docs/usage.md#conductor-reminders).

Click the gauge beside Settings to see Codex limits and local reset times. The gauge shows the percentage left in the most constrained current Codex window. Select a window to inspect its **Limit used** chart, or choose **Daily tokens** for account-wide counts where available. Hover over the chart or focus it and use the arrow keys to inspect values.

[Usage history](docs/usage.md) stays on this Mac. A reset time passing alone never counts as a fresh reading.

## Working with the team

| Role | How it works |
| --- | --- |
| Conductor | Your main chat, with a read-only shell and tools to plan, delegate, review and steer work. |
| Coordinator | Supervises a group of tasks across worktrees from a read-only shell. Can send a message directly to you in the main chat. |
| Worker | A reusable coding thread. Starts on an isolated branch by default. Choose **Share** in the worktree picker to collaborate in an existing checkout. |
| Subagent | A one-shot helper. A worker’s helper shares the worker’s checkout and permissions. A conductor’s helper reads the main checkout or a selected worktree. Its result appears under its name and model in Full Stream. |

**Overview** shows running turns against each limit. Set each limit from 1 to 64. Lowering a limit lets running turns finish, and a full pool leaves the other pools free to start work. Existing projects keep their worker and subagent limits and start with four coordinator slots.

When **To do** and **In progress** tickets outnumber running workers and a local worker or coordinator slot is free, Conductor can wake your idle main thread. After three seconds of stable demand, it sends an internal summary of ready work and unmet dependencies. This uses a Codex turn. The scheduler leaves delegation decisions to the conductor and respects project and thread pauses.

Choose **Spawn Subagent…** in a conductor or worker thread to run a focused check. Pick an enabled model and reasoning effort for that task, or leave the project default selected. Conductor uses the subagent default, then the worker default, then a quick model when available. Open the subagent’s name in the chat or inspector to see its transcript. Subagents cannot delegate further.

The main chat opens in **For You** with your requests, answers, messages addressed to you and errors. Choose **Full Stream** to follow internal discussions, agent results, progress updates and tool activity. Your choice is saved per project. Approval requests remain available in both views.

Agents use `project_message_conductor` for internal updates and `project_message_user` to address you and inform the conductor. Both routes keep the sender’s identity and stay off the board. **Board DMs are public** and steer the recipient or queue the message for an idle thread.

Agents have [direct project tools and a shell interface](docs/tools.md). They are instructed to batch work, run independent jobs in the background and use a script when a batch is a poor fit. `project_batch` supports ordered and parallel calls.

Choose **Reply in This Chat** from a completed message’s context menu or click the reply arrow. The composer shows the author and an excerpt. Click the excerpt to jump to the original or click × to remove the quote. Replies stay in the current chat, even when you quote another agent’s report. In the main chat you can reply only to messages visible in **For You**. Attach any files you want to send again.

Open the inspector (⌥⌘I) to [browse files shared in chat](docs/artifacts.md), jump to a source message, or pin a local file, folder or app. A pinned build follows the same path across rebuilds.

### Markdown and local commands

The composer styles Markdown as you type and keeps the source editable. Paste a rectangular spreadsheet range to create a Markdown table with the first row as its header. Use **Copy table** to paste the cells back into a spreadsheet or **Copy** to copy a code block.

On a connected local project or host, **Run** on a completed `sh`, `bash`, `zsh` or `shell` block opens a review sheet. Check every line and the working directory. An agent thread uses the selected worktree when available. [Multiplayer chat](docs/multiplayer.md#chat-with-people) uses the project root. **Run Locally** executes the command in `/bin/zsh` with your Mac permissions outside the Codex sandbox. **Cancel** dismisses the review. Once started, **Stop** interrupts the command. The sheet shows up to 64 KiB of combined output.

### Side chats

Choose **Project → New Side Chat** (⌥⌘J) for a blank conversation. To ask about a specific message, click the two bubbles beside its Copy button or right-click and choose **Start Side Chat from Message**. Expand **Message context** to review the text before sending. Conductor includes up to 32 KiB of the selected text and marks any truncation. The side chat stays attached to the original conversation when you switch tabs. A side chat started from **For You** can read only that view of the main chat. A side chat started from **Full Stream** can also read internal messages. Switching views keeps the original scope.

Each question sends the displayed context and side chat messages to Codex using your ChatGPT account. Codex can also request the attached conversation’s messages and read text files in its checkout, including uncommitted edits on disk. A worker’s side chat sees that worker’s worktree. Keep secrets out of accessible files and messages. Side chats cannot run commands, write files, post to the board or steer another thread.

On a command approval, **Ask subagent** immediately sends the command and any supplied reason and working directory for an explanation using the project default. To choose the model and reasoning effort first, click the arrow beside **Ask subagent**, make your selection, then click **Ask subagent** in the popover. You still decide on the approval card. Resolving the request discards its linked chat.

Choose a model and reasoning effort below the side chat editor. Your choice applies only to that chat, including retries. **Use project default** follows the project’s subagent settings. Each active reply uses one subagent slot. Idle chats use no slots. Use **+** for another chat and the chat title to switch. **Stop** interrupts just that reply. **Retry** repeats a stopped or failed request, including when all subagents were busy. **×** hides the panel, and the title-bar bubbles reopen it. Conductor keeps chats and drafts in memory for this project session, even when you switch threads or projects. Use the trash button to discard one chat. Unsent drafts disappear when the app quits. Side chats disappear when the project host stops.

### Prompts

In **Project Settings → Prompts**, select a role and create or select a named prompt. Use the role checkboxes to share it. Move it up or down to change its order for the selected role. Edits to shared text apply to all checked roles. Duplicate a prompt to customize a separate copy.

![Prompt library with independent role assignments and ordering](docs/images/prompts.png)

**Preview prompt** shows the text joined with blank lines, followed by standing instructions. Use **Context → Move to role…** to turn existing all-role text into a single-role prompt. Save a library as the default for new projects if desired. Existing projects keep their own copies.

Conductor supplies the concatenated role text at Codex’s developer-instruction level alongside thread identity and tool guidance. Changes take effect on the next turn. The provider retains its own built-in instructions and permission enforcement. **Context** also holds shared file paths and project memory that agents can append to.

### Controls

| Shortcut | Action |
| --- | --- |
| Return / ⇧Return / ⌘Return | Send or steer / insert a line break / queue a separate turn |
| ⌘1 / ⌘2 / ⌘3 / ⌘4 | Conductor / overview / tickets / board |
| ⌘K | Search the project and open a matching message |
| ⌘N / ⌘T | Create a worker / ticket |
| ⇧⌘P | Pause or resume the project |
| ⌥⌘I / ⌃⌘S | Toggle inspector / sidebar |

In **Tickets** (⌘3), open **All statuses** to check any combination of statuses. **Clear All** leaves the list empty until you check a status or choose **Select All**. Search narrows the selected statuses. The count includes matches inside collapsed branches. Parents appear for context even when they don't match. Changing statuses keeps your search and collapsed branches. Editing the search expands the tree.

The **Worktrees** heading and the inspector’s **Delegated threads** heading show how many workers are running across the project. Starting workers count, as do workers with an active turn and queued follow-ups. Paused, stopping, idle and queued-only workers are excluded. Coordinators can occupy worker slots but are excluded from this count, as are the conductor and subagents. Filtering tickets leaves the inspector’s ticket and artifact lists unchanged.

In **Project Settings → Worker stop messages**, choose Conductor or a coordinator to receive internal notifications when workers finish, pause, stop or fail. Assignment results normally return to whoever assigned the work.

You can ask Conductor to [send a thread’s or worktree’s reports to a coordinator](docs/tools.md#routing-reports). A thread rule takes priority over a worktree rule. The selected coordinator receives the assignment result once, including when the project has a different default for worker stop messages. A parent waiting on that work gets a short status update. Direct messages to you or Conductor keep their original destination.

While there are unfinished tickets, Luna checks the project 30 seconds after Conductor goes idle and every five minutes thereafter. Each check uses your signed-in account and requires the enabled `gpt-6-luna` model. Luna can read ticket and agent details and send one internal message to wake Conductor. Pausing the project stops checks.

Press **↑** in an empty desktop agent composer to edit your latest message. Right-click a prompt or answer and choose **Delete Message** to remove it from local history and search. Deleting a queued prompt cancels delivery. Sent prompts may still be part of the live Codex session. Attached files stay on disk.

The desktop app remembers your reading position per thread and view. **Latest** resumes following new messages. Multiplayer channels remember their read counts on this Mac across connections.

Hover over your message in a desktop agent thread and click the pencil, or right-click and choose **Edit Message**. **Save Changes** updates a queued message in place. **Send Revision** sends a new message with the original attachments and reply context. It preserves chat history and does not undo earlier actions.

Pause stops new dispatches and requests interruption of active turns. **Resume Project** also releases threads you paused with **Pause Thread**. Agent-requested holds, stops and failures still require separate attention. Review any partial work before resuming. Closing the project window (⌘W) follows the same checks as quitting (⌘Q). When [Standard and Metal are paired](docs/daemons.md#using-both-editions), quitting one edition leaves shared work and multiplayer hosting active while the other app or either menu item stays connected. Local services stop after the last app and menu item disconnect. Turn on [Run Conductor in the background](docs/daemons.md) in **Global Settings** to keep that edition’s menu item and services active after you quit. The menu bar item lets you reopen Conductor and reconnect. Interrupted threads require explicit review and resume after restart. Schedules run while the project is open and the Mac is awake, with missed runs coalesced.

Use the branch name in the title bar to review changes. A worker finishing typically moves its ticket to **Review**. Marking a prerequisite **Done** releases its dependents. Code integration is a separate decision. Inspect and commit the worker’s code before merging or cherry-picking its branch.

While local services run in solo mode on `main`, Conductor checks about once a minute for clean, merged worktrees. It retires idle threads and removes a checkout only when every worker sharing it has tickets and all of those tickets are **Done**. Branches and thread history remain. Paused, scheduled, queued or active work, side chat replies and reads, unresolved approvals and local changes (including untracked files and ignored build outputs) keep the checkout in place. Git must confirm the branch tip is an ancestor of `main`, so squash merges and cherry-picks may need manual cleanup.

## Multiplayer

Choose **Project → Multiplayer…** to host a project or join from another Mac over direct TLS or SSH. The host owns the Conductor and ticket queue, and clients run assigned workers with local accounts and permissions. Clients can review and optionally apply shared settings before accepting work. See the [multiplayer guide](docs/multiplayer.md) for invite handling, Git sync, and disconnecting or detaching.

## Control from a phone

To pair the native iOS app or a phone browser, open **Conductor → Mobile Control…** in Standard or **File → Mobile Control…** in Metal. **Pairing grants access to every current and future project hosted by that edition**, including hidden and background projects. Phones can read chats, change tickets and direct agents using the Mac’s account and permissions. Mobile control, command approvals and native Terminal access start off. Terminal requires a separate grant per device and gives full shell access as the Mac user. Choose **Stop Mobile Control** to revoke all devices for that edition.

The [mobile setup guide](docs/mobile.md) covers building the iOS app, trusted HTTPS, pairing, Terminal and revocation. Give each edition a dedicated hostname because browser cookies are shared across ports.

## Build and check

The deployment target is macOS 14 or later. Use a recent Xcode toolchain with SwiftPM’s `swiftbuild` build system, Git and Rust stable via rustup. Both Mac editions bundle the pinned Rust Codex engine (0.178.0). The first build downloads its dependencies and needs several GB of disk space. SwiftMath is pinned in [Package.resolved](Package.resolved).

```sh
scripts/build-app.sh release
scripts/test-daemons.sh release
open dist/Conductor.app
dist/Conductor.app/Contents/MacOS/conductorctl doctor
swift test
swift test -c release
```

The build script produces an ad-hoc signed app for local use. The [service smoke test](docs/daemons.md#verification) uses an isolated copy and leaves Login Items unchanged. The doctor command checks account type and available models without starting a turn. Standard tests use temporary Git repositories, simulated provider events and native rendering checks. [Live integration tests](docs/architecture.md#verification) require explicit opt-in.

Run the packaged app for account access and model sessions. Both debug and release bundles include the engine, sandbox helper and licenses. A missing or incompatible engine blocks new sessions. See [packaging and offline verification](Native/CodexBridge/ENGINE.md#packaging-and-upgrades).

## Boundaries

- Codex owns shell sandboxing and approval decisions. Conductor provides native review cards for supported app-server requests. **Full access** removes the worker sandbox. Managed Codex policies can apply additional restrictions. Project tools have their own role checks and can commit tickets or dispatch workers even from a read-only coordinator.
- Chat, tickets, settings, queues and worktrees have [different storage and recovery rules](docs/architecture.md). Conductor stores local state in the current Mac user account. When you enable mobile control, that Mac serves the web interface and native app requests. Keep the Mac awake and protect access to your HTTPS endpoint.
- The UI uses SwiftUI, AppKit and native Markdown and math layouts. Unsupported formulas fall back to source. An offline WebKit preview runs HTML demos with local assets in the demo’s folder. Ask for `Demos/<name>/index.html` and open its link or use **Project → Preview HTML…**.
- Codex saves the tools available when a session starts. On an older idle thread, use **New Codex Session…** to get the current tools. Earlier messages remain in local history. The new model context starts with project settings, without replaying the previous chat.
