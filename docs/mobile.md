# Control Conductor from your phone

Use the [native iOS app](#build-the-ios-app) or a current phone browser. Both connect directly to the Mac or through your HTTPS proxy. They use the Mac’s existing Codex account, permissions and allowance. Keep the Mac awake and reachable. Keep Conductor open or enable [Run Conductor in the background](daemons.md).

**Pair only a device you trust with every project in this edition.** On the Mac, open **Conductor → Mobile Control…** in Standard or **File → Mobile Control…** in Metal. Check the edition shown. Mobile control starts off. To start it, consent to phone control of all current and future projects hosted by this installation, including hidden and background projects. Selecting a project on the phone only changes the view. Phones can read chats and board posts, change tickets, send instructions and interrupt work. Instructions can cause changes through full-access workers.

Leave command approvals off to keep reviews on the Mac. Enabling them lets every paired phone approve or decline eligible one-time commands during this run. File edits and other permission prompts stay on the Mac. Stop and restart mobile control to change this choice. [Terminal](#use-terminal-on-ios) requires separate consent and bypasses command approvals.

## Choose an HTTPS address

Use a dedicated hostname for each edition, with no other apps on that host. For example, give Standard `https://standard.example.org` and Metal `https://metal.example.org`, with separate local listener ports. **Changing only the port leaves browser cookies shared** ([RFC 6265 §8.5](https://www.rfc-editor.org/rfc/rfc6265.html#section-8.5)). Conductor blocks simultaneous use of the same HTTPS hostname by both editions under one Mac user. Choose a different hostname and pair each edition separately. If Serve gives you one hostname, reserve it for one edition.

Enter the HTTPS origin, including any nonstandard port, without a path, credentials, query or fragment. The phone uses standard TLS certificate validation. Use a trusted chain and a certificate matching the address. Never bypass a trust warning. A pairing code does not authenticate the server.

## Private access with Tailscale Serve

1. Connect the phone and Mac to the same tailnet. Restrict tailnet access to the intended users and devices. Ensure MagicDNS and HTTPS certificates are available. Check `tailscale serve status` for existing routes. Choose a free local port, such as 8787.
2. On the Mac, run [Tailscale Serve](https://tailscale.com/docs/reference/tailscale-cli/serve) in a terminal and follow any enablement prompt. Leave the command running. Use Serve for private access. Funnel exposes a service to the internet.

   ```sh
   tailscale serve http://127.0.0.1:8787
   ```

3. In **Mobile Control**, choose **HTTPS proxy**, enter the full `https://…ts.net` address printed by Serve and set **Local port** to `8787`. Choose **Start Mobile Control**. Conductor listens only on IPv4 loopback. Keep Tailscale connected on the phone.
4. [Pair the phone](#pair-the-phone). When finished, stop mobile control and press Control-C in the terminal to end this foreground Serve route. Check `tailscale serve status` again.

Another VPN works if the phone can reach a trusted HTTPS endpoint for this Mac. Use a proxy on the Mac or the direct TLS option below. A VPN IP alone doesn't provide a matching HTTPS certificate.

## Public HTTPS domain or IP

Prefer private access. With a public address, anyone who can reach the listener can load the pairing page and attempt to connect. Limit inbound traffic with a firewall or access gateway. Conductor provides no relay, DNS registration, certificate issuance, router configuration or denial-of-service protection. Verify that the Mac has a reachable address or appropriate inbound mapping. Carrier-grade NAT can prevent inbound connections.

### HTTPS proxy on the Mac

Point a dedicated DNS name at the public address. Configure an HTTPS reverse proxy on the same Mac with a phone-trusted certificate. For example, a [Caddy reverse proxy](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy) can use this site block after you replace the example name and arrange DNS, firewall rules and certificate validation.

```caddyfile
control.example.org {
    reverse_proxy 127.0.0.1:8787
}
```

In **HTTPS proxy**, enter `https://control.example.org` and local port `8787`, then choose **Start Mobile Control**. Expose only the HTTPS front end. Never forward the loopback HTTP port from the router. The proxy handles plaintext project data, bearer tokens and cookies. Use a proxy you trust, disable caching and avoid logging private headers or request bodies.

Forward the entire site at the root as HTTP/1.1 to `127.0.0.1`, preserving `Host` (including any nonstandard port), `Origin`, cookies, `Authorization`, `X-Mobile-*` and `X-Request-ID` headers. Have the proxy overwrite `X-Forwarded-Proto` with `https` for HTTPS requests. Forward POST bodies with a content length. A host rewrite, subpath, chunked request body or missing header can cause a rejection. Remove the proxy route when done so it can't expose another service that reuses the port.

### Direct TLS

Direct TLS requires TLS 1.2 or later. Install the TLS server certificate, private key and required intermediate certificates in the Mac's Keychain. Both Mac and phone must trust the chain. Restrict incoming connections **before** starting. Direct TLS listens on all interfaces at the URL's port, defaulting to 443. Configure the firewall and any router to pass the correct TCP port to the Mac.

Choose **Direct TLS**, enter a URL such as `https://control.example.org:8443`, click **Choose Identity & Start…** and select the matching Keychain identity. For a literal IP such as `https://203.0.113.10:8443`, replace the example address and use a certificate with that exact IP in its `iPAddress` subject alternative name. A DNS certificate for a name pointing at the IP won't match an IP URL. See [TLS identity matching](https://www.rfc-editor.org/rfc/rfc9525.html#section-6.4). Never proceed through a certificate warning.

## Build the iOS app

Skip this step for browser access. For iPhone or iPad running iOS 17 or later, open [ConductorMobile.xcodeproj](../iOS/ConductorMobile.xcodeproj) in Xcode with a Swift 6.2 or newer toolchain. Keep the full checkout because the app shares protocol files with the Mac. Select the **ConductorMobile** scheme. Let Swift Package Manager resolve SwiftTerm 1.99.6 and review its SwiftTermBuildInfoPlugin before enabling it to generate version and terminal data.

For a physical device, select your team under **Signing & Capabilities** on the app target and use a unique bundle identifier if needed. Select the device as the run destination and choose **Product → Run**. See Apple’s [device setup guide](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices). Allow local network access when connecting over the LAN. Camera access is only needed for scanning.

## Pair the phone

1. With Mobile Control running, choose a **Renewal window** of 12 hours, 1 day, 3 days or 7 days (default). Click **Pair a Phone**. Keep the sheet open and Conductor active. Switching apps on the Mac, closing the sheet or choosing **Cancel Code** cancels the code. It works once for up to five minutes. Ten wrong guesses invalidate it.
2. By default the QR contains only the address. Enter the code separately or choose **Copy Code**. **Include code in QR for automatic pairing** puts the secret in the URL fragment. Anyone who scans it can pair, and scanners or browser history may retain it.
3. Choose one way to connect.

   - **Native app** — In **Connect to Mac**, tap **Scan QR Code** or enter the HTTPS address manually. Fill in any missing code and choose a recognizable device name. Tap **Review Connection**, compare the full address with the Mac and tap **Pair Device**. The app keeps credentials in this device’s Keychain, accessible while unlocked.
   - **Browser** — Open the displayed HTTPS address in a current browser that supports Web Locks. Enable JavaScript, cookies and site storage for that hostname. Conductor uses local storage to coordinate pairing and disconnects across tabs. Check the address, enter a device name and code, then tap **Pair phone**. An unpaired browser can submit a QR code automatically as “My phone”. A Home Screen installation with separate cookies needs its own pairing.

4. Check the new entry on the Mac. **Done** keeps mobile control on. Choose a project on the phone and verify its name and any displayed ID before acting. Refresh the list if a project is waiting for the Mac. In the browser, **Connection → Switch project** clears unsent drafts and attachments.

## Renewal and interrupted requests

Access tokens last 15 minutes. Connected clients renew automatically as needed. The browser also offers manual renewal under **Connection**. Each successful renewal replaces both tokens and resets the selected window from that moment. The deadline is at most seven days away, but repeated renewals can keep access alive indefinitely. Ordinary requests alone do not extend it. Reusing a spent refresh token revokes that pairing. If renewal is interrupted or access expires, check the device list and pair again if prompted.

Each running edition admits **one authentication attempt per second** across all devices, projects and source addresses. Pairing, renewal, failed access checks and browser reconnection with only a refresh cookie start a one-second cooldown. During that second the Mac returns HTTP 429 before checking credentials, even for already paired devices. A rejected request does not extend the cooldown. An image upload admitted before the cooldown can finish if the same credentials remain valid.

Outside the cooldown, requests with valid access tokens, including terminal traffic, do not spend the budget. Clients wait after pairing and renewal. Respect `Retry-After` and stagger attempts from other devices. Repeated attempts from one source can temporarily interrupt all phones in that edition. The other edition has its own budget. If a terminal write is interrupted, check the result on the Mac before typing it again.

After a network interruption, reconnect and check the project, conversation or command result before trying again. The clients do not automatically replay changes. A lost response can mean the Mac already acted. If a project’s host or account changes, refresh the project list and reselect it. Other projects can remain available.

## Use Terminal on iOS

**Terminal gives full shell access as the Mac user.** It can read or delete files outside projects and run commands without agent sandbox restrictions or approval prompts. Leave it off unless you trust the device with that account. Browser sessions cannot use Terminal. **iOS** in the device list means the client requested the native protocol. Conductor does not attest the device’s operating system or verify that it runs the official app. Terminal requires both the paired native credentials and your separate approval for that device on the Mac.

1. On the iOS **Projects** screen open **Connection settings** and compare **Device ID** with the iOS entry on the Mac. Device names are supplied by the phone. Turn on **Terminal** for that entry and confirm **Allow Terminal**.
2. On the phone choose **Terminal → Start Shell**. Each device can open one interactive `/bin/zsh -f` in the Mac user’s home folder with a minimal `PATH` of `/usr/bin:/bin:/usr/sbin:/sbin`. Check the working directory and review pasted text for line breaks that could execute commands.
3. Tap **Close** to end the shell. Leaving Terminal or backgrounding the app requests closure. If communication breaks, the Mac closes the shell after 30 seconds without terminal requests or 15 minutes without input. Start a fresh shell after an interruption and verify previous commands before repeating them.

Closing a shell leaves permission enabled. Turn off **Terminal** on the Mac to close the shell and withdraw permission while keeping project access. Device revocation, session expiry and stopping mobile control also end terminal access. **Deliberately detached processes can keep running** after shell closure or revocation. Check and stop those jobs on the Mac separately.

## Browser chat

### Reply to a message

Tap **Reply** on a completed message, then send text, images or both in the same chat. Tap the quote to jump to the original. Use **×** to cancel the quote and keep the rest of your draft. The reply includes an excerpt. Attach any images you want to share again.

In the main chat, only messages visible in **For You** can be quoted. If you switch views while drafting a reply, return to the original view or cancel the quote before sending. If the original is no longer available, select a new message or cancel the quote.

### Attach images to a chat

Open a chat and tap **Attach images** beside the message box, or paste an image into it. Tap the × on a thumbnail to remove it. You can send just the images or add a message. **Steer** adds them to the current turn. Use **Chat controls → Queue as a new turn** to send a follow-up instead.

- Choose up to three images per message. JPEG, PNG and WebP work in current phone browsers. HEIC and HEIF require browser support. Choose files up to 20 MiB and 32 megapixels each. The phone prepares still JPEG or PNG copies up to 2,048 pixels on each side, with a combined limit of 4 MiB. For a reverse proxy, allow JSON POST bodies up to 6 MiB at `/api/images`.
- Previews stay in the phone tab until you send. Unsent drafts belong to that chat and are cleared when the page closes, reloads or the pairing ends. A rejected send keeps the draft while paired. If a connection drops during a send, check the conversation before retrying.
- Sent images go to the agent through the Mac’s Codex session. Conductor retains the copies in `MobileImages` under the project’s local application support folder for queued turns and history. The phone cannot browse that folder. At 1,024 images or 256 MiB per project, new uploads stop. To free space, remove only copies you no longer need on the Mac. Removing a copy also makes it unavailable to past messages and retries.

## Limits and disconnecting

- Each edition accepts up to eight paired sessions. The Mac tracks up to 524,288 authenticated requests per access token and 4,096 distinct changes per project grant. Renewal resets the request count and preserves the project’s action history. Use the Mac for complete transcripts, tool output, local files and settings.
- In iOS **Connection settings**, choose **Revoke Access on Mac** to end the pairing. **Disconnect on This Device** only removes local access. The Mac session remains until revoked or expired. In the browser, choose **Connection → Disconnect this phone**.
- A local disconnect or lost credential does not confirm revocation on the Mac. If sign-out cannot be confirmed, the client clears its local session and warns you. Only a reachable server can clear the browser’s HttpOnly cookies. If offline, clear site data for the dedicated hostname before using that browser again.
- For a lost phone, failed sign-out or unexpected device, open **Mobile Control** on the Mac and choose **Revoke** beside the device. **Stop Mobile Control** ends every pairing and outstanding code for that edition. Review recent activity if access was unexpected.
- If the project host stops responding or cannot confirm a device revocation, Conductor can automatically stop mobile access for every device in that edition. **Waiting for host confirmation** means the listener has stopped locally and the Mac is waiting for the project host to acknowledge revocation. **Host revocation unconfirmed** means that acknowledgment never arrived. An action already in progress may still finish. Check recent activity on the Mac before restarting mobile control.
- Switching projects or quitting with background operation enabled can leave phones connected. Quitting cancels unused codes. Stopping services ends the listener. After a service restart, start mobile control and pair again. Remove external proxy and forwarding rules separately. Revocation cannot undo submitted work or erase information already read.
