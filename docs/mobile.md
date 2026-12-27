# Control an open Mac project from your phone

Use **Project → Mobile Control…** in the Mac app. Each project starts with mobile control off. The phone runs a small web app served by that Mac. It uses the same project, running threads, permissions and ChatGPT allowance. You don't sign into Codex on the phone or create another agent.

**Only pair a phone you trust with the project.** It can read chats, ticket summaries and board posts, send instructions, steer work and pause, resume or stop eligible threads. Instructions can cause real changes using the Mac's existing permissions, including any full-access workers. Command approvals are a separate option and start off. Leave them off to keep review on the Mac.

Keep the Mac awake and reachable. Keep the app open or enable [Run Conductor in the background](daemons.md). Use a dedicated HTTPS hostname for this project, with no other apps on that host. Cookies are shared across ports. The address must be an HTTPS origin such as `https://mac.example.ts.net` or `https://control.example.org:8443`, without a path, credentials, query or fragment.

## Private access with Tailscale Serve

1. Connect the phone and Mac to the same tailnet. Restrict tailnet access to the intended users and devices. Ensure MagicDNS and HTTPS certificates are available. Check `tailscale serve status` for existing routes. Choose a free local port, such as 8787.
2. On the Mac, run [Tailscale Serve](https://tailscale.com/docs/reference/tailscale-cli/serve) in a terminal and follow any enablement prompt. Leave the command running. Use Serve for private access. Funnel exposes a service to the internet.

   ```sh
   tailscale serve http://127.0.0.1:8787
   ```

3. In **Mobile Control**, choose **HTTPS proxy**, enter the full `https://…ts.net` address printed by Serve and set **Local port** to `8787`. Choose **Start Mobile Control**. Conductor listens only on IPv4 loopback. Open the printed HTTPS address on the phone, with Tailscale connected.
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

In **HTTPS proxy**, enter `https://control.example.org` and local port `8787`, then choose **Start Mobile Control**. Expose only the HTTPS front end. Never forward the loopback HTTP port from the router. The proxy handles plaintext project data and cookies. Use a proxy you trust, disable caching and avoid logging private headers or request bodies.

Forward the entire site at the root as HTTP/1.1 to `127.0.0.1`, preserving `Host` (including any nonstandard port), `Origin`, cookies and request IDs. Have the proxy overwrite `X-Forwarded-Proto` with `https` for HTTPS requests. Forward POST bodies with a content length. A host rewrite, subpath, chunked request body or missing header can cause a rejection. Remove the proxy route when done so it can't expose another service that reuses the port.

### Direct TLS

Install the TLS server certificate, private key and required intermediate certificates in the Mac's Keychain. Both Mac and phone must trust the chain. Restrict incoming connections **before** starting. Direct TLS listens on all interfaces at the URL's port, defaulting to 443. Configure the firewall and any router to pass the correct TCP port to the Mac.

Choose **Direct TLS**, enter a URL such as `https://control.example.org:8443`, click **Choose Identity & Start…** and select the matching Keychain identity. For a literal IP such as `https://203.0.113.10:8443`, replace the example address and use a certificate with that exact IP in its `iPAddress` subject alternative name. A DNS certificate for a name pointing at the IP won't match an IP URL. See [TLS identity matching](https://www.rfc-editor.org/rfc/rfc9525.html#section-6.4). Never proceed through a certificate warning.

## Pair the phone

1. Scan the QR code or open the displayed HTTPS address in a current phone browser. Verify the host and certificate. By default the QR contains only the address. The phone needs JavaScript and cookies.
2. On the Mac choose a **Session length** of 12 hours (default), 1 day, 3 days or 7 days and click **Pair a Phone**. Keep the code private. Choose **Copy Code** to paste it on the phone, or enable **Include code in QR for automatic pairing** and scan the updated QR. An unpaired phone submits the code automatically as “My phone”. The page removes the query from the address bar, but scanners and proxies may retain the URL. Use the address-only QR if you cannot trust those logs. For manual pairing, on the phone enter a recognizable device name and the code, then tap **Pair phone**. Case, spaces and dashes don't matter. Each code works once for up to five minutes. Ten incorrect attempts invalidate the code. Switching away from Conductor, dismissing the sheet or choosing **Cancel Code** invalidates it.
3. Check the project name on the phone and the newly paired device on the Mac. **Done** keeps access on. The phone icon in that project's title bar shows the number of paired sessions, including idle phones. Click it to check last activity, expiry or revoke a device. Device names are supplied by the phone.
4. To extend access before expiry, open **Connection** on the phone and tap **Renew session**. This starts the same duration from now without requiring a code. Refreshing the page and normal activity leave the deadline unchanged. An expired or revoked phone needs a new code.
5. Optionally use **Add to Home Screen** in Safari's Share menu or Chrome's menu. Pair again if the installed web app opens with a separate cookie store.

## Reply to a message

Tap **Reply** on a completed message, then send text, images or both in the same chat. Tap the quote to jump to the original. Use **×** to cancel the quote and keep the rest of your draft. The reply includes an excerpt. Attach any images you want to share again.

In the main chat, only messages visible in **For You** can be quoted. If you switch views while drafting a reply, return to the original view or cancel the quote before sending. If the original is no longer available, select a new message or cancel the quote.

## Attach images to a chat

Open a chat and tap **Attach images** beside the message box, or paste an image into it. Tap the × on a thumbnail to remove it. You can send just the images or add a message. **Steer** adds them to the current turn. Use **Chat controls → Queue as a new turn** to send a follow-up instead.

- Choose up to three images per message. JPEG, PNG and WebP work in current phone browsers. HEIC and HEIF require browser support. Choose files up to 20 MiB and 32 megapixels each. The phone prepares still JPEG or PNG copies up to 2,048 pixels on each side, with a combined limit of 4 MiB. For a reverse proxy, allow JSON POST bodies up to 6 MiB at `/api/images`.
- Previews stay in the phone tab until you send. Unsent drafts belong to that chat and are cleared when the page closes, reloads or the pairing ends. A rejected send keeps the draft while paired. If a connection drops during a send, check the conversation before retrying.
- Sent images go to the agent through the Mac’s Codex session. Conductor retains the copies in `MobileImages` under the project’s local application support folder for queued turns and history. The phone cannot browse that folder. At 1,024 images or 256 MiB per project, new uploads stop. To free space, remove only copies you no longer need on the Mac. Removing a copy also makes it unavailable to past messages and retries.

## Limits and disconnecting

- Each project accepts up to eight sessions. Each pairing permits up to 524,288 authenticated requests and 4,096 distinct actions that change state. Renewal preserves these counts and the original permissions. Use separate hostnames and listener ports for concurrent projects. Joining, hosting, disconnecting, refreshing the Codex account or changing project authority invalidates outstanding pairing codes and sessions. Restart mobile control on the Mac and pair again. When joined to a host, the phone can control only eligible local threads in that session.
- The phone shows selected transcript entries, up to 96 threads and 96 recent tickets. Long entries can be shortened. Use the Mac for complete history, tool output, local files, project settings and reviews unavailable on the phone. If a send loses its connection, check the conversation before sending again.
- **Allow command approvals from paired phones** enables eligible one-time shell command approvals and declines for all phones paired during that run. It never automatically accepts a request. File edits, additional permissions and other prompts stay on the Mac. Stop and restart mobile control to change this choice.
- On the phone open **Connection** and choose **Disconnect this phone**. If the phone is offline or lost, choose **Revoke** beside its entry on the Mac. If you see an unexpected device, stop mobile control and review recent activity immediately.
- Switching projects keeps access on. **Stop Mobile Control** revokes all sessions and outstanding codes for this project. With background operation enabled, quitting the app cancels the unused pairing code and keeps already paired phones connected. Stopping the services ends all project listeners. Disconnecting can't undo work already submitted or erase information already read on the phone. Remove any external proxy or forwarding rules separately.
