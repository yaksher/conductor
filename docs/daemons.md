# Keep Conductor running after you quit

**Run Conductor in the background** is off by default. Enable it if you want open projects to keep working, serve paired phones or host multiplayer sessions after you quit the app. Each edition has its own background setting and menu item.

## Setup

1. Open the built **Conductor.app** from the location where you plan to keep it. Choose **Global Settings** and turn on **Run Conductor in the background**. Closing the project window or quitting with active work, mobile control or a hosted multiplayer session also offers **Run in Background**, even with no guests connected. Choose **Cancel** to stay in the app or **Quit Anyway** to leave the app. Shared work may continue while another app or menu stays connected.
2. If macOS asks for permission, click **Open Login Items…** or go to [System Settings → General → Login Items & Extensions](https://support.apple.com/guide/mac-help/change-login-items-extensions-settings-mtusr003/mac) and allow Conductor to run in the background. To withdraw a pending request, choose **Remove Request** in Global Settings. On some versions this pane is called **Login Items**.
3. Click the Conductor icon in the menu bar and check for **Conductor services are running**. Use **Open Conductor** to return to your projects or **Background Settings…** to change the setting.

If permission is pending, denied or unavailable, keep Conductor open for work you want to finish. Check the status in Global Settings before quitting. Moving, replacing or rebuilding a locally signed app can require enabling the item again. Use the complete app bundle with its signed helpers and LaunchAgent.

With background activity enabled, choose **Global Settings → Restart Menu Bar Item** to relaunch just the menu helper. Conductor checks that the foreground app is connected to both services first. Restarting preserves login settings. Only the windowed app appears in the Dock and Command-Tab switcher.

If the setting is on but the menu item stops launching after an update, keep the app open and choose **Global Settings → Repair Menu Bar Registration**. Conductor checks that the app is connected to both services before it removes and registers the login item again. Approve the item in System Settings if prompted, then check the menu before quitting. Conductor can ask macOS to start an enabled item once per outage. It never replaces the registration automatically.

## Using both editions

Keep Standard at `Conductor.app` and Metal at `metal/Conductor.app` under the same private distribution folder. Move the whole folder together while both apps and their background services are stopped. Compatible builds in these locations share one project host and writer. Opening the same folder in both apps joins the existing work. Each edition restores its own open projects and has its own menu and mobile listener.

A device paired with an edition can access every project opened live in that edition during the host session, including hidden and future projects. Opening the same project in both editions makes it available to both sets of paired devices. Review **Mobile Control** in both apps before sharing a project. When an edition loses its last app and menu connection, its phone listener stops after the shutdown grace period. Its management helper can remain active to serve shared work.

## What stays active

While the Mac is awake and you remain signed in, the same host and management processes keep the projects open. Reopening the app reconnects to them. Active turns, scheduled dispatches and side chat replies can continue to use your account. Agents with write access can still change files. Reopen Conductor to handle outstanding approvals. Copy unsent drafts and save pending settings before quitting.

Choose **Stop Mobile Control** or **Stop Hosting…** if you want to end access before leaving. See [mobile control](mobile.md#limits-and-disconnecting) and [multiplayer](multiplayer.md#disconnect-or-detach). Pausing dispatch alone leaves listeners active.

Background operation does not prevent sleep or preserve live sessions across logout, a reboot or a service failure. The menu can start again at login. A new host starts without live projects. Open the project, check changes and review interrupted turns before resuming them. A new hosting session needs a new invite.

## Stopping services

Open Conductor and turn off **Run Conductor in the background** in **Global Settings**. The app can keep working while it is open. For paired installations, disable background operation and quit in both editions to stop the shared host. The services stop after the last client disconnects. Allow a few seconds for shutdown. Revoking background permission in macOS also ends background operation, which can interrupt work if the app is closed.

## Verification

From the source checkout, run the following commands with the same build configuration.

```sh
scripts/build-app.sh debug
scripts/test-daemons.sh debug
```

The smoke test checks signatures and uses a temporary bundle, home directory and Git project. A test app opens two clients, checks board updates and starts loopback-only multiplayer and mobile listeners. It verifies that an unused pairing code expires on app exit. No phone is paired. A test menu client holds the same connections as the real menu without registering with macOS. The test verifies that both services stay alive across app exit and reconnection, that removing the menu leaves both listeners active and that final shutdown releases the journal lock. A cold start with both original helpers checks durable history and requires hosting to start fresh.

To check a signed pair, run the following commands with both bundles built from the same checkout. Each run uses a disposable home, signed test clients, a test menu and two loopback-only phone listeners. It checks shared board delivery and writer lifetime, separate management processes, menu and listener scope, and activity reporting before the other edition opens the project.

```sh
scripts/test-daemons.sh release dist/Conductor.app --paired
scripts/test-daemons.sh release dist/metal/Conductor.app --paired
```

The test skips the interactive permission dialog, menu UI and live model turns. To check permission handling manually, use a disposable macOS account and a test project. Check the default setting, cancellation and denial, then grant permission and host without peers. Quit and reopen from the menu, confirm the same session is active and turn background operation off with the app open. Stop hosting and quit. For broader coverage, see the [regression suite](architecture.md#verification).
