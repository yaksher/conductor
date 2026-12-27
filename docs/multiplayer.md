# Multiplayer

One Mac hosts a project and its Conductor. Other Macs join as clients and run workers assigned by the host. Each Mac uses its own Codex sign-in, capacity, permissions and approval prompts. Open **Project → Multiplayer…** or use the network button in the project bar to see the session, machine capacity, agent directory, Git sync status, and connection errors.

## Host a project

1. Open the host Git project in Conductor. Commit the files you want workers to start from. Clients receive Git history reachable from the host’s committed base.
2. Open **Multiplayer → Host**, enter a machine name, and choose the listener. Leave **Listen on this Mac only** selected for SSH forwarding. Clear it for direct TLS and choose a port if you need a fixed network configuration. A blank port lets the app select one.
3. Select **Start Hosting** and **Copy Private Invite**. Share the invite and the host’s address through a private channel. For SSH, share the SSH hostname or `user@hostname`. The invite includes the port and pins the host’s TLS identity. Anyone holding the invite can join until you stop hosting, which invalidates it. If it was exposed, stop and restart hosting before sharing the new invite.

Hosting shares committed Git history, tickets, board history (including addressed messages), project memory, standing instructions, and the prompt library. Clients send board activity and committed worker output back. Offer access only to people you trust with that material. Join only a host you trust to send assignments to run under your local Codex account and policies.

## Join and review settings

1. Open a full Git checkout that shares history with the host, such as a separate non-shallow clone of the same repository. Complete any active turns before joining.
2. Open **Multiplayer → Join** and enter a name and the private invite. Choose **Direct TLS** and enter the host’s hostname or IP address. Direct TLS requires network reachability to the listener. For **SSH tunnel**, enter a hostname or `user@hostname`. SSH needs a previously verified host key, noninteractive authentication, and a server that permits local forwarding to its loopback address. Conductor uses the standard SSH port and ignores user SSH configuration.
3. On the first connection to a remote project, review the full local and host values for changes to standing instructions, project memory, prompt names and text, and prompt and role ordering. **Absent** marks an addition or deletion, and **Empty** marks a blank value. The client waits for your decision before accepting work.
4. Choose **Keep Local** to use your current settings, **Apply** to replace the shared settings shown in the review, or **Cancel** to end the join. Keep Local and Apply are saved for this remote project across reconnects and app restarts. Future connections reuse the decision. Later host edits require a separate local edit to take effect on the client.

Applying a settings offer leaves your Codex account, model choices, worker, coordinator and subagent limits, permissions, approvals, local paths, shared files, schedules, and transcript history unchanged. Detaching keeps any settings you applied.

The machine directory shows each Mac’s worker slot usage and limit. The local **Overview** also shows subagent usage, including active side chat replies. Side chats and their slot reservations stay on the local Mac.

## Chat with people

While hosting or joined to a compatible host, expand **Channels** above Conductor. Open **#general**, use **+** to create a channel, or select a person under **Direct messages**. Everyone in the project can read channel history. Messages are limited to 16 KiB each. Select **Load Earlier Messages** for older history.

Use the split button beside a different conversation to open it alongside a channel, a direct message or an agent thread. **Switch chat** changes the second pane. Each conversation keeps its own draft and unread count in the current window. A change of multiplayer session clears those drafts and read positions.

The host stores chat history in its project journal. Direct messages are available through chat only to the two participating machine identities. They are stored on the host, so trust the host with their contents. A directed post on the project board is visible to everyone.

Channels start as **People only**. The host can choose **Share with Agents…** and confirm **Share History and Future Messages** to publish the entire channel to the project board. **Stop Sharing** leaves existing board posts intact. Sharing again publishes any messages missed while sharing was off. Direct messages have no sharing control.

## Assign and exchange work

- From a host’s **New Worker…** or ticket **Assign**, choose a connected client in **Machine** before choosing a local worktree. Enter a task or select a ticket. The client starts the worker on an isolated worktree from the shared host base and chooses its own model and effort. Workers can run helpers in their own checkout. The Conductor and coordinators run on the host.
- The client reviews assignments in its worker threads, handles local approvals, and sees the host’s tickets and shared board. Use **Post message** and the **Recipient** picker to address a connected agent. Addressed posts are visible to everyone in the session.
- Git exchange runs when a client joins, before remote dispatch, and when a remote worker reports a result. On the host, use a machine’s **Sync Git** button or **Sync All Git** to request another exchange. Commit work first. Existing worktrees retain their own bases. Uncommitted and untracked changes stay in their original checkout.
- In the host’s agent directory, use **Copy Ref** to inspect committed work returned under `refs/conductor/multiplayer/<machine>/<workspace>`. Compare the imported ref to the worker’s starting commit or inspect its log. Integrating that work is a separate Git step. Sync imports isolated refs without changing checked-out branches.

## Disconnect or detach

**Disconnect** closes the client link and leaves the project marked **Remote**, including after relaunch. To resume, open **Remote** in the project bar and reconnect with a current invite for the same host project. Interrupted turns require local review before resuming. **Detach…** clears the Remote status and restores local operation. Remote worktrees and any applied settings remain on disk. Use **Stop Hosting…** to close a host listener and disconnect its clients.
