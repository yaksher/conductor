# Files shared in chat

Open the inspector with **⌥⌘I**. **Artifacts** shows project pins first, then the newest files shared across all threads. Choose **See all** to browse the list and load earlier shares. Use an item's menu to reveal it in Finder, copy its path or jump to its source message. A manually pinned file offers **Show in Chat** when its path appears in the loaded history.

Pin a shared item with the pin button, or use the **+** pin button to pick a local app, file or folder. For a current build, choose the app at a stable location such as `dist/Conductor.app`. Rebuilding there keeps the pin useful. Renaming a file, removing its worktree or clearing a provider cache can make a link unavailable. Unpinning leaves the original file untouched.

## Opening a file or app

Click a local Markdown link, an attachment or an artifact. Documents open in the default macOS app. Use **Show in Finder** in the attachment’s context menu, folder button or image actions menu to find the file on disk. Chat and inspector media keep their built-in preview controls. Use **Open in Default App** in the menu to open a media file separately. HTML demos stay in the offline viewer.

For apps, review the full path and choose **Open App** only if you trust that build. Conductor asks macOS to launch a different build of itself separately and leaves the current app running. If another build owns the running services, the new build may be unable to connect. To switch builds, [stop the services](daemons.md#stopping-services) first.

Use `[Build](dist/Conductor.app)` for a build in the sender’s checkout. Enclose paths with spaces in angle brackets, as in `[Build](</Users/me/My Project/dist/Conductor.app>)`, or use a file URL like `[Report](file:///Users/me/My%20Project/report.pdf)`. Opening a document outside the current checkout requires confirmation. Executables, scripts, installers and unrecognized formats are shown in Finder.

## What appears

Only project conversations contribute to this list. Side chats accept text only. Their messages and context stay out of the artifact index.

- Files attached to user messages, including pasted images. The composer keeps pasted bitmaps under `Attachments` in this project's local application data.
- Markdown links to common documents, media, apps, archives and HTML demos, including Markdown images. Write `![Draft](renders/draft.png)` or `[Download](reports/first%20pass.pdf)`. Relative paths use the sender's checkout. The same rule applies to a worker result or a report delivered into another conversation.
- Completed Codex image generations when the provider returns a local `savedPath` under a project checkout or its managed generated-image directory. Conductor discards inline generation data. Older chats can show existing links, but Conductor cannot recover an image that was never recorded.

Plain path mentions, source-code links, shell output, code examples and remote links do not create artifacts. New messages enter the list when complete. Each path appears once, ordered by the most recent message that shared it. To compare different iterations, give each output a different filename. An artifact refers to the current file on disk and keeps no snapshot of its contents.

Chat previews raster images up to 64 MiB and 80 megapixels. It preserves pasted PNGs and converts clipboard TIFF images to PNG with a maximum long edge of 4,096 pixels. Audio and video open in native playback controls on demand. The model receives their file paths.

## Local storage and limits

Pins live in `artifact-pins.json` beside the project's SQLite journal, outside the repository. The index reads journal entries in batches of 32 on a separate read-only connection. It loads about 40 new paths at a time and merges incoming shares by journal sequence. It keeps a bounded live list until you request more history. It considers up to 64 items per message and parses Markdown in messages up to 128 KiB. Attachments are handled separately from Markdown.

Automatic indexing of chat links stays inside the project or one of its managed worktrees, outside hidden files and folders. Explicit local user selections and provider image outputs have separate access rules. An absolute link elsewhere can be followed manually without adding it to the index. Conductor rejects remote URLs, traversal, symbolic links, hard-linked files and special files for previews. Image thumbnails read a bounded amount from a checked descriptor. Media playback restricts external references. HTML files outside project checkouts are available through Finder only.

## Image thumbnails

The composer shows attached images as thumbnails. Click a thumbnail to preview the full image or use its **Remove** button to take it out of the draft. Scroll the attachment strip to review longer selections. If an image has no preview, the composer shows its filename and the reason.

Chat groups adjacent image thumbnails and wraps them when space is tight. Click a thumbnail to expand it. Its **Image actions** menu offers **Pin**, **Show in Finder**, and **Copy Path**. Files without previews still show their names and available actions.
