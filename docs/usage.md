# Codex account usage

The sidebar gauge shows the lowest remaining percentage among current Codex windows. If only other buckets are reported, it uses the lowest remaining percentage among those. A label such as **5h** is the length of the window. Open the gauge for its exact reset time on this Mac, the other reported limits, and a refresh button. A missing reset time is shown as unavailable. When the time passes, the gauge waits for a new reading. Percentages cannot establish whether the backend will accept the next request.

- **Limit used** plots actual percentage readings for the selected window. Click a row to switch windows. The first observation is shown on its own. Lines break at reported resets and after gaps longer than six hours. Blank intervals have no observations.
- **Daily tokens** shows up to 30 reported days of account-wide token counts. The chart preserves the calendar dates supplied by Codex. Missing dates are left blank. These counts and rate-limit percentages measure different things. There is no conversion between them.
- Hover or use the left and right arrow keys while the chart has focus to inspect a value. Select **Account settings** for sign-in details.

## Conductor reminders

Ask “How much Codex usage is left?” or “Notify me when we reach 10% remaining.” The local Conductor can use `project_usage` to check current windows, set a one-time threshold, list pending reminders or cancel a threshold. The percentage follows the sidebar gauge. If the threshold has already been reached, the tool reports it immediately.

Pending percentages are saved per project. While the project is running, Conductor checks incoming updates and refreshes about every five minutes with a reminder pending, even with the sidebar hidden. A reading at or below several thresholds produces one internal message. It can steer an active turn or wake an idle Conductor, which uses Codex capacity. Pauses hold delivery until resume. An unavailable or expired reading never counts as zero.

## Source and refresh behavior

The installed Codex 0.178.0 app-server schema exposes account-wide `account/rateLimits/read` and sparse `account/rateLimits/updated` notifications. Conductor merges updates by bucket and window, retaining omitted values. It reads limits on connection and checks about every five minutes while the sidebar is active, or when a reset passes. It asks for `account/usage/read` daily counts when the panel opens, caching the result in memory for five minutes. Refresh requests both again. Older servers or some accounts may return no windows, no daily history, or an unsupported-method error. Each chart works independently.

## Local storage

There is no server history of percentage readings in this schema. Conductor records observations under `~/Library/Application Support/Conductor/Usage/samples.json`, outside project and multiplayer data. The private file contains timestamps, percentages, reset times and SHA-256 keys derived from the user, account, bucket and window. It contains no credentials, email addresses, raw IDs, token counts, prompts or project paths. If either stable identity is missing, readings stay in memory for the session.

Conductor keeps at most 512 samples per series and the 32 most recently observed series. It coalesces repeated readings within five minutes and changes within one minute of the same reset period. It prunes readings older than 30 days on writes. To clear local history for all accounts, [stop the services](daemons.md#stopping-services) and remove that file.
