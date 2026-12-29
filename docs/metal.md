# Conductor Metal experiment

Conductor Metal is an experimental AppKit and Metal frontend for ConductorCore. Start with the demo to try the renderer without opening a real project. Use the standard app for established workflows.

## Build locally

Use macOS 14 or later, a Metal-capable Mac and a recent Xcode toolchain with SwiftPM’s `swiftbuild` build system. Run these commands from the repository root.

```sh
scripts/build-metal.sh
app="$PWD/dist/metal/Conductor Metal.app"
metal="$app/Contents/MacOS/ConductorMetal"
codesign --verify --deep --strict "$app"
```

The default is a release build. Use `scripts/build-metal.sh debug` for debugging. The script signs locally with an ad hoc signature unless you set `CODE_SIGN_IDENTITY`. It verifies the helper and app signatures before replacing the previous Metal build.

The app has its own Dock identity (`local.conductor.metal`). Its bundle contains `ConductorMetal`, `conductorctl`, the app icon and ConductorCore resources. The script checks both executables for direct SwiftUI linkage. It leaves `dist/Conductor.app` alone and neither installs an app nor starts background services.

## Try the renderer

Run one command at a time in the same shell. Quit the interactive demo before starting another mode.

```sh
"$metal" --demo
"$metal" --benchmark
"$metal" --benchmark "$TMPDIR/conductor-metal"
```

The demo uses a synthetic conversation with 10,000 messages. Try scrolling away from the latest message and resizing the window. The benchmark renders offscreen, prints frame timings and exits. It still needs Metal and a graphical macOS session. The optional argument is a file prefix in an existing writable directory. The example writes `conductor-metal-home.png` and `conductor-metal.png`, replacing files with those names. Timings describe this workload on the current machine.

## Open a project

Replace the example path with the folder of an existing project. Choose one mode.

```sh
"$metal" --browse "/path/to/project"
"$metal" --project "/path/to/project"
```

- `--browse PATH` reads saved history without starting the project engine or taking the writer lock. Use it to inspect a project owned by another window or background host.
- `--project PATH` runs the engine inside the Metal app. The regular app, a background host and Metal share the same project data. Only one writer can own the project at a time. If it is busy, browse history or stop the current owner before retrying. Closing a regular window may leave its background host running. Never remove the lock file to force access.

Use a trusted test repository for live work. The in-process engine does not hand work off to a daemon when you quit. Finish or stop active work before quitting.

macOS may request access to protected folders such as Desktop, Documents or Downloads. Grant access only for folders you intend to use. Live agent work requires Git, a local Codex CLI or supported desktop installation, ChatGPT sign-in and network access. Commands can change files according to the configured permissions. Review command and folder access requests before approving them. Demo and benchmark runs need no Codex login or model calls.

## Navigate a project

Drag the sidebar divider to resize the worktree list. Choose a thread or open Overview, Tickets or Message board. Switching pages preserves the current draft and reading position. In Tickets, expand a parent to see its children, filter by status or text, and use the row menu for actions. The board supports searching and loading older posts. Everyone in the project can read board messages, including directed ones.

The thread inspector shows artifacts and open tickets. At less than 790 points of available main pane width, the inspector covers part of the thread. Close it or click the exposed thread to resume editing. Opening a side chat temporarily hides the inspector and may hide the sidebar. Each side chat keeps its own draft. Side chats can read thread messages and checkout text files, including uncommitted edits.

| Shortcut | Action |
| --- | --- |
| ⌘O / ⇧⌘O | Open a project live / browse saved history |
| ⌘1 / ⌘2 / ⌘3 / ⌘4 | Conductor / Overview / Tickets / Message board |
| ⌘[ / ⌘] | Previous / next thread |
| ⌃⌘S / ⌥⌘I | Toggle sidebar / inspector |
| ⌘J / ⌥⌘J | Toggle side chats / start a side chat |
| ⌘K / ⌘F | Search project / thread |
| ⇧⌘F / ⇧⌘L | Switch For You and Full Stream / jump to latest |
| ⌘L / ⌘U | Focus message / attach files |
| Return / ⌘Return | Send or steer / queue a message |
| Shift-Return / ↑ in an empty composer | Insert a line break / edit the last message |
| ⌘N / ⌘T | New worker / new ticket |
| ⇧⌘P / ⌘, | Pause or resume the project / project settings |

The demo and saved history have no editable composer. Live controls depend on the thread, connection and project permissions. The Metal transcript supports common Markdown such as headings, emphasis and code blocks. Rich formatting can differ from the standard app. Use a message’s copy action to get the original text.

## Verification and limits

Run `swift test --filter ConductorMetalTests` in a graphical macOS session. The tests use disposable project storage. They exercise the demo, read-only pagination and filtering, writer ownership, agent creation during quit, and cancellation of a local widget script. They leave the provider disconnected. The benchmark also checks scrolling and resizing a very long message, including rendering its last line. Its offscreen frame times include waiting for GPU completion and exclude display presentation.

History is a read-only snapshot. Refresh to see changes made by the writer. If another process owns the project, opening it in live mode falls back to history. Wait for agent creation to finish before switching projects or quitting. Either transition cancels a running widget and waits for its cleanup. Widget scripts execute locally with your Mac permissions and can change files. Review scripts before running them.
