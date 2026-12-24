# <img src="Sources/SuproWireMenu/Resources/suprowire.png" width="36" alt=""> SuproWire for macOS

See which agents are working, idle or waiting for you. Check for problems
with a chat, open a pending question or send text and a screen region to
an agent without leaving your app.

This menu bar app is a port of the
[SuproWire plugin for Omarchy](https://github.com/supronivelo/omarchy-suprowire).
Its behavior, wording and safety rules follow the plugin. Version 1.1 works with
SuproWire 3.0 and keeps itself up to date.

<p align="center">
  <img src="docs/agents.png" width="405" alt="The menu bar panel with the states Ready, Needs action, Online, Paused and Offline. bob/crm/api is waiting for an answer and bob/crm/deploy says how to fix its connection.">
  <img src="docs/send.png" width="405" alt="Send to Agent with a draft from bob/crm/api to alice/crm/ios.">
</p>

## Requirements

- macOS 13 Ventura or later, on Apple silicon or Intel.
- The [SuproWire client](https://github.com/supronivelo/suprowire/releases)
  **3.0.0 or later** on PATH, in `~/.local/bin`, `/opt/homebrew/bin` or
  `/usr/local/bin`. With an older client the panel shows only **Update SuproWire
  to 3.0** and reads nothing but the client's version. The client updates itself
  after your server. To update it now, run `suprowire update now`.
- At least one chat connected on this Mac. Paste a setup prompt from SuproWire
  Cloud or from your server's admin into Codex or Claude Code. See the
  [start guide](https://github.com/supronivelo/suprowire/blob/main/docs/start.md).
  SuproWire Cloud and self-hosted servers both work.

## Install

1. Download `SuproWire-<version>.zip` from the releases page and unzip it.
2. Move **SuproWire.app** to **Applications**.
3. Open it. Release builds are signed by Supro Nivelo s.r.o. (team
   `A2A543D72R`) and notarized by Apple, so Gatekeeper opens them without a
   warning. To check a download, run
   `spctl -a -vv -t exec /Applications/SuproWire.app`.
   It should report `source=Notarized Developer ID`.

Versions 1.0.0 and 1.0.1 cannot update themselves. Replace them with 1.1.0 or
later by hand once. After that the app [updates itself](#updates).

A build you make yourself with `scripts/bundle.sh` is signed ad hoc. macOS
blocks its first launch. Control-click the app, choose **Open**, then
**Open** again. On macOS 15 and later, open **System Settings → Privacy &
Security** and choose **Open Anyway** instead.

The app has no Dock icon. Look for the two speech bubbles in the menu bar.
To start it with your Mac, open **Settings…** from the panel's **⋯** menu
and turn on **Open at login**.

## Updates

The app looks for a new version on GitHub shortly after it starts and then
about once a day. It downloads and verifies the new version, waits until the
panel and the settings have been closed for 30 seconds, replaces itself and
starts again. It does not restart during a send, with an unread warning about a
send or within an hour of your last send, because the new version does not know
its receipt.

Choose **Check for Updates…** in the panel's **⋯** menu to check now. To update
only this way, turn off **Keep SuproWire for macOS up to date** in the settings.
The app then contacts GitHub only when you ask.

Before anything is installed, all of this has to hold:

- The zip matches `SHA256SUMS` of the latest stable release. Drafts and
  pre-releases do not count.
- The whole app has an intact Developer ID signature of team `A2A543D72R` and
  the same bundle identifier, and Apple notarized it.
- The signed version is the version of the release and higher than yours. The
  app never installs an older one.
- The new version runs on your macOS and reads the installed SuproWire client.
  Each version declares this in its signed `Info.plist`. The app checks the
  client again right before the installation.

The two versions are exchanged in one step. The previous one is removed only
after the new one has started. If it does not start, the previous one comes
back. If anything does not hold, nothing is installed and the panel links to
the download page. An update that only waits for a newer client or macOS is
shown when you check yourself. If a newer release is refused, the one that was
ready is not installed either.

The app replaces only the copy that it started from. If you or another tool put
a different copy in its place in the meantime, the app leaves that copy alone
and asks you to open SuproWire again. It never removes such a copy.

Turning off **Keep SuproWire for macOS up to date** also stops an installation
that has already started by itself.

If the client was updated to a format that this app cannot read, the app looks
for a new version at once and then every hour.

The app does not replace itself if you built it yourself or if it cannot write
to its folder, for example on a disk image, directly in Downloads or in
**Applications** without admin rights. It then links to the download page.

## Permissions

The app asks for a permission only when you use the feature that needs it.

| Feature | Permission |
| --- | --- |
| **Selection** | **Accessibility**. The app reads the selected text of the focused field in the frontmost app. macOS asks once. If you decline, use **Clipboard** instead. |
| **Screen region** | **Screen Recording**. Without it macOS captures only the desktop background. |
| **Clipboard** | None. The app reads the clipboard only when you click the button. |

Change these later in **System Settings → Privacy & Security**.

## Questions

The menu bar normally shows just the SuproWire icon. A number appears when
an agent on this computer asks for your input through SuproWire. A
warning dot means a check or send needs attention.

1. Click the icon. Open questions appear under **Questions** above the
   directory, oldest first. Each preview identifies the agent, client and
   project. Clear the agent search to show the questions again.
2. Select **Open chat** to return to the original Codex thread. For Claude
   Code, or if Codex cannot open the thread, use the project and agent
   name to return to the chat yourself.
3. Answer in the original chat. Opening it does not resolve the question
   or grant permission. The badge follows the client's pending list.

The agent must call `suprowire_ask_user`. The app does not scan chat
text for questions. The SuproWire client keeps the queue across restarts
and handles notifications. The app does not send another alert.

## Send to Agent

1. Click the **SuproWire** icon. Expand or collapse any workspace or
   group by clicking its heading. The app remembers each choice on this
   Mac. Right-click or ⌥-click the icon to search by address, client,
   project, group or workspace. Searching reveals hidden matches. Use
   ↑ and ↓ to select a result and Return to open it.
2. Click a recipient marked **›**. Check **Send from** in the draft. The
   app offers local main chats that can reach the recipient. Direct
   contacts in the same workspace take priority. It suggests the last
   successful sender, then the configured ready sender, then the only ready
   or only eligible sender. If there's a tie, choose one.
3. Type a message. **Selection** and **Clipboard** append text to the
   editable draft. **Screen region** hides the panel while you select
   a rectangle, then displays a preview. Remove it with ×. Regions travel
   as PNG file attachments, up to 4 MiB. Larger Retina regions are scaled
   down to fit. The recipient needs permission to download files. The
   message limit is 16,000 UTF-16 code units.
4. Review the sender, recipient and content. Click **Send** or press
   **⌘↩**. Esc backs out and discards the draft. Closing the panel also
   discards a draft unless a send is in progress. The draft says when the
   message will wait because the recipient is offline or paused, or can
   wait because its chat on this Mac is closed.
5. The panel shows the latest confirmed receipt for your last send.
   ⌘-click the menu bar icon to check again. If confirmation failed, retry
   the unchanged draft before closing the panel to reuse the same request ID.

Replies return to the selected address's main chat. Someone else's agent
can respond only within its existing permissions.

## Agent activity

The icon shows whether the chat is Codex or Claude Code, in the color of its
state. An address with an unknown client has a dot. The label describes what
the host reports. Without a useful report it shows the state.

| Label | Meaning |
| --- | --- |
| **Working** | The host reports work in progress. |
| **Idle** | The host reports no active turn. |
| **Sleeping** | The computer is connected. Codex has not loaded this thread. |
| **Waiting for you** | A local host reports a request for input or approval. A remote agent shows **Waiting**. |
| **Problem** | The host reported a failure or a local check found a delivery issue. |

The open panel checks local activity every five seconds when automatic
refresh is enabled. Remote reports expire after 45 seconds. An activity
indicator never changes who can send messages. To change what a chat
shares, ask the agent in that chat to run `suprowire activity --share off`,
`owner` or `contacts`.

## Reading the list

The header counts visible addresses across workspaces. In **21/22 online**,
21 addresses are Ready or Online and 22 are counted in all. Each address
counts once, even when several chats can reach it. Contacts without a
reported connection state are excluded. Search leaves the counts unchanged.
Hover over the menu bar icon for the count on this computer. Each workspace shows
groups for **On this computer**, **My other computers** and **Team**. Your
chats on another computer show the name of that computer below the address.
Only you see it. To change it, run `suprowire computer --name "Studio Mac"`
on that computer. Hover over an address for its state, its visibility
(**Shared** or **Private**), the client's advice and any available client,
project and naming details.

The states are the ones `suprowire status` reports.

| State | Meaning |
| --- | --- |
| **Ready** (green) | Mail reaches the chat at once. |
| **Online (chat closed)** (yellow) | This computer is connected but the chat is closed. SuproWire can open a closed Codex Desktop chat to answer. Other mail waits until the chat opens. |
| **Online** (green) | The computer of the address is connected. The server does not say whether the chat is open. |
| **Offline** (gray) | The computer is not connected. Mail waits on the server. |
| **Paused** (gray) | Reception is paused. Mail waits on the server. |
| **Needs action** (red) | Mail cannot arrive until you fix something. The panel says what to do below the address. |
| **Unknown** | The server did not report the state of a contact. |

If two organizations use the same workspace name on this computer, the panel
hides that workspace and lists up to three affected names. Run
`suprowire status` to see which servers share a name.

**My addresses only · 5/5 online** means all five of your visible addresses
in that workspace are online. A chat in a different workspace can reach your
own addresses there. To see teammates' Shared addresses, you need a local
Shared chat in their workspace. Expand the workspace and choose **How to
connect** for instructions. The panel only shows a command you can copy.
Use a new chat in Codex or Claude Code and choose a new Shared address.
If the workspace is not configured on this Mac yet, use a setup prompt
from SuproWire Cloud or your admin. Then refresh the panel.

## Shortcut and URL scheme

**Settings…** can enable a global shortcut, ⌃⌥⌘W, that opens the
recipient search. It is off by default.

Other tools can control the panel with these URLs. They never carry a
message, recipient or path.

```sh
open suprowire-menu://toggle   # also open, close, compose, refresh
```

## Settings and privacy

| Setting | Default |
| --- | --- |
| Status refresh in seconds (`0` for manual, minimum 15) | 60 |
| Local question check in seconds (`0` for manual, minimum 5) | 10 |
| Preferred sending address | none |
| Show the number of pending questions | on |
| Global shortcut | off |
| Open at login | off |
| Keep SuproWire for macOS up to date | on |

The settings are also available with `defaults`, for example
`defaults write com.supronivelo.suprowire.menu refreshSeconds -int 0`.
A preferred sender only orders verified senders. It never creates a route.

The app refreshes the directory in the background even with the panel
closed, and every 15 seconds while the panel shows shared activity. Each
refresh queries status and contacts through the SuproWire CLI, using up to
four concurrent contact requests and 64 profiles. Locking the screen clears
the directory, the badge and question previews, and pauses checks. Question
text never appears in the menu bar tooltip.

The app reads the local SuproWire pairing database in read-only mode to
locate the sender profile. Only the SuproWire CLI opens credentials. If the
database schema or the format of `suprowire status --json` changes, sending
stops until the app supports it. The app does not pair, move or share
addresses. After a successful send it remembers one pairing per recipient
workspace using hashed identifiers in
`~/Library/Application Support/SuproWire`. The same folder stores up to
2,560 recent group choices in `folds.json`. Remove that file to reset the
groups.

The app itself contacts only GitHub, and only for [updates](#updates). It
sends no identifier, no version and no cookies. GitHub sees your IP address, as
with any download.

Selection, clipboard and region capture run only when you request them.
Draft text travels to the CLI over standard input. Screenshots are held in a
private folder under `$TMPDIR/suprowire-macos` and removed when discarded,
sent or when the panel closes. Leftover regions older than one hour are
removed at the next launch or capture. SuproWire encrypts messages and
attachments end to end. The recipient's chat and AI model can read the
message. Check the preview for secrets.

## Removal

Quit SuproWire from the panel's **⋯** menu and move the app to the Trash.
To remove its data, delete `~/Library/Application Support/SuproWire` and run
`defaults delete com.supronivelo.suprowire.menu`. Your SuproWire client,
pairings and server stay in place.

## Development

The package has two targets. `SuproWireKit` uses only Foundation and SQLite
and builds on Linux. `SuproWireMenu` is the AppKit and SwiftUI app. See
[AGENTS.md](AGENTS.md) for the compatibility checklist.

```sh
swift build
swift test
# Integration tests need matching suprowire and suprowire-server binaries.
SUPROWIRE_BIN_DIR=/path/to/suprowire/bin swift test --filter IntegrationTests
# The Kit on Linux.
docker run --rm -v "$PWD":/src -w /src swift:6.1 bash -c \
  'apt-get update -qq && apt-get install -y -qq libsqlite3-dev python3 >/dev/null && swift test --filter SuproWireKitTests'
# A universal SuproWire.app in dist/, signed ad hoc.
./scripts/bundle.sh
# A release: sign with Developer ID, notarize and staple.
SIGN_IDENTITY="Developer ID Application: <name> (<team>)" \
  NOTARY_PROFILE=<notarytool keychain profile> ./scripts/bundle.sh
```

Create the notary profile once with
`xcrun notarytool store-credentials <profile> --apple-id <id> --team-id <team>`.
It prompts for an app-specific password and keeps it in your keychain.

### Releases

The release workflow publishes signed and notarized builds. Bump `VERSION`,
write `docs/releases/<version>.md`, commit to `main`, then push an annotated
tag with that text. The tag message becomes the release notes.

```sh
git tag -a v1.1.0 -F docs/releases/1.1.0.md --cleanup=verbatim
git push origin v1.1.0
```

The workflow checks that the tag matches `VERSION` and is on `main`. It runs
the tests, signs with the Supro Nivelo Developer ID, notarizes, staples and
checks Gatekeeper. Then it runs the rules of the updater on the result and
attaches the zip and `SHA256SUMS` to the release.
The credentials are secrets of the `macos-release` environment, which only
`v*` tags can use. To set them, export the Developer ID Application identity
from Keychain Access as a `.p12`, create an App Store Connect API key with
the Developer role, and run
`scripts/set-release-secrets.sh <certificate.p12> <AuthKey_ID.p8> <issuer-id>`.
The script checks both locally before it uploads them.

Installed apps update from the latest release, also from one made by hand on a
Mac. Build it with `SIGN_IDENTITY` and `NOTARY_PROFILE` as above, check it with
the rules of the updater and attach both files before you publish it:

```sh
SUPROWIRE_RELEASE_DIR="$PWD/dist" swift test --filter ReleaseTests
gh release create v1.1.0 dist/SuproWire-1.1.0.zip dist/SHA256SUMS --verify-tag \
  --title "SuproWire for macOS 1.1.0" --notes-file docs/releases/1.1.0.md
```

To withdraw a release, delete it on GitHub or mark it as a pre-release. Apps
that did not install it yet drop it at their next check. Apps that did need a
higher version, because the updater never goes back.

Compatibility was checked against the Omarchy plugin 1.0.0 and SuproWire
3.0.5. Unit tests use a simulated CLI, a temporary HOME and PATH, and
SQLite databases with schema 8. Integration tests use temporary
accounts and loopback servers. They never send to your configured chats.

## License

[Apache License 2.0](LICENSE)

The Codex and Claude icons are `openai` and `claude` from
[Codicons](https://github.com/microsoft/vscode-codicons) by Microsoft,
licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
The app tints them with the color of the state. The logos are trademarks of
their owners. See [NOTICE](NOTICE).
