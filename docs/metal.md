# Conductor with the Metal renderer

This edition of Conductor is an experimental AppKit and Metal frontend for ConductorCore. Start with the demo to try the renderer without opening a real project. Use the standard app for established workflows.

## Build locally

Use macOS 14 or later, a Metal-capable Mac, Rust stable via rustup and a recent Xcode toolchain with SwiftPM’s `swiftbuild` build system. Run these commands from the repository root.

```sh
scripts/build-metal.sh
app="$PWD/dist/metal/Conductor.app"
metal="$app/Contents/MacOS/ConductorMetal"
codesign --verify --deep --strict "$app"
```

The default is a release build. Use `scripts/build-metal.sh debug` for debugging. The script signs locally with an ad hoc signature unless you set `CODE_SIGN_IDENTITY`. It verifies the helper and app signatures before replacing the previous Metal build.

The app has its own Dock identity (`local.conductor.metal`). The bundle includes `ConductorMetal`, `ConductorHost`, `ConductorManagement`, `conductorctl`, the Metal menu LaunchAgent, the app icon, ConductorCore resources and SwiftMath fonts. The script checks all four executables for direct SwiftUI linkage. It leaves `dist/Conductor.app` alone and does not install an app or register a login item.

Both Swift configurations include the signed Rust Codex engine and its sandbox helper. The first build downloads the pinned source and dependencies. Allow several GB for the build cache. Use the [offline checks and upgrade instructions](../Native/CodexBridge/ENGINE.md#packaging-and-upgrades) to verify the packaged engine and restart older helpers safely.

## Try the renderer

Run one command at a time in the same shell. Quit the interactive demo before starting another mode.

```sh
"$metal" --demo
"$metal" --benchmark
"$metal" --benchmark "$TMPDIR/conductor-metal"
```

The demo uses a synthetic conversation with 10,000 messages. Try scrolling away from the latest message and resizing the window. The benchmark renders offscreen, prints frame timings and exits. It still needs Metal and a graphical macOS session. The optional argument is a file prefix in an existing writable directory. The example writes `conductor-metal-home.png` and `conductor-metal.png`, replacing files with those names. Timings describe this workload on the current machine.

## Switch from the standard app

The bundled Metal app reads and writes Standard’s recent and hidden projects, appearance, new-project prompts and turn limits, sidebar width, chat expansion, widget rail layout, human chat read counts and per-project **For You** or **Full Stream** selection. Switch back to Metal or open the project picker to refresh the list. Demo and benchmark runs use separate preferences.

Standard’s recent projects appear first. Selecting one opens it live, even if you previously browsed its history. Metal keeps additional local projects and history entries. Use **File → Browse History…** to read a snapshot without opening a live session. Metal skips automatic live attachment for saved history entries until you open them live.

On first launch, Metal imports the main window position and compatible local reading positions. Pixel offsets and ambiguous last-message bookmarks are skipped. Window and reading positions then stay local to Metal.

Both editions already use the same project settings, journals and usage history. The transfer does not copy credentials, device access, approvals, widget trust, active sessions or login item registration. Review background operation separately for this copy of Conductor.

## Open a project

Replace the example path with the folder of an existing project. Choose one mode.

```sh
"$metal" --browse "/path/to/project"
"$metal" --project "/path/to/project"
```

- `--browse PATH` reads saved history without starting the project engine or taking the writer lock. Use it to inspect a project owned by another window or background host.
- `--project PATH` opens a live client of the bundled host. Use the executable inside the signed app for live work. The host owns the journal writer and the management helper handles delegated work and mobile control.

Compatible builds at `Conductor.app` and `metal/Conductor.app` in the same private distribution folder share one authenticated host socket and one project writer. Open the same project live in either edition to join it. Each edition retains its own management socket, menu and mobile access. Keep the pair together when moving it. A standalone Metal installation uses private sockets. If a different host owns a checkout, browse its history or stop that host before retrying. Closing a window may leave the background host running. Never remove the lock file to force access.

### Keep a project running after quit

In **Global Settings**, turn on **Run Conductor in the background**. Metal uses its own login item (`local.conductor.metal.menu`). Approve it in macOS Login Items if prompted. Wait until the menu reports that both services are running before quitting. Use **Open Conductor** in the menu to reconnect. **Background Settings…** opens the controls for the same app copy. See [background operation](daemons.md) for recovery, shutdown and limits.

macOS may request access to protected folders such as Desktop, Documents or Downloads. Grant access only for folders you intend to use. Live agent work requires Git, ChatGPT sign-in and network access. Commands can change files according to the configured permissions. Review command and folder access requests before approving them. Demo and benchmark runs need no Codex login or model calls.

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
| ⇧⌘P | Pause or resume the project |
| ⌘, / ⌥⌘, | Project settings / global settings |

The demo and saved history have no editable composer. Live controls depend on the thread, connection and project permissions. The Metal transcript supports common Markdown such as headings, emphasis and code blocks. Rich formatting can differ from the standard app. Use a message’s copy action to get the original text.

### Usage and prompts

Click the gauge at the bottom of the sidebar. Choose a usage window to see **Limit used**, or select **Daily tokens** for reported account totals. Hover over a plot or use the left and right arrow keys to inspect readings. The refresh button requests fresh data. Limit history comes from observations on this Mac. Missing readings can leave gaps. Press Escape or click outside the panel to dismiss it.

Open **Project Settings → Prompts** to select a role. Move prompts up or down to change their order for that role. Editing a shared prompt changes its text for every assigned role. Uncheck a role to remove just that assignment. **Preview prompt** shows the combined text including standing instructions. **Copy** copies that text to the system clipboard. Deleting a prompt and restoring defaults each require confirmation. Use **Cancel → Discard changes** to leave the saved library unchanged.

Use **File → Multiplayer** to host or join a session. Hosting defaults to loopback. Treat the invite as private. Use **File → Mobile Control** to review access and revoke devices. Pairing covers every project opened live in Metal during the host session, including hidden and future projects. A project opened in both editions is available to devices paired with either. Choose **Stop Mobile Control** in each edition where you want to revoke access. See [shared background operation](daemons.md#using-both-editions).

## Verification and limits

After a release build, run the following offline lifecycle check from the repository root.

```sh
scripts/test-daemons.sh release "dist/metal/Conductor.app" --offline
```

Use `debug` for a debug build. The probe signs temporary clients, opens a disposable Git project twice, checks event delivery and the writer lock, then verifies menu handoff, reconnection and a cold start with the original helpers. It skips network listeners, pairing, login registration and model calls. Omitting `--offline` runs the additional loopback listener checks described in [daemon verification](daemons.md#verification).

Run `swift test --filter ConductorMetalTests` in a graphical macOS session. The tests use disposable project storage. They exercise the demo, read-only pagination and filtering, writer ownership, agent creation during quit, and cancellation of a local widget script. They leave the provider disconnected. Set `CONDUCTOR_CAPTURE_DIR` to an empty writable directory before running the tests to save light and dark fixture images, including the prompt sheet and the two usage plots composited at their sidebar position. Run the benchmark from inside the signed bundle to check that SwiftMath can typeset a fraction with its packaged fonts. The benchmark also checks scrolling and resizing a very long message, including rendering its last line. Its offscreen frame times include waiting for GPU completion and exclude display presentation.

History is a read-only snapshot. Refresh to see changes made by the writer. If an unrelated host owns the project, use history until that host releases the writer lock. Wait for agent creation to finish before switching projects or quitting. Either transition cancels a running widget and waits for its cleanup. Widget scripts execute locally with your Mac permissions and can change files. Review scripts before running them.
