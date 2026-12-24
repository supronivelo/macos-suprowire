# SuproWire for macOS

A native menu bar port of the Omarchy plugin
[`supronivelo/omarchy-suprowire`](https://github.com/supronivelo/omarchy-suprowire).
The plugin is the source of truth for behavior, wording and safety rules.
Port changes from it; do not redesign them here.

| Here | Plugin |
| --- | --- |
| `Sources/SuproWireKit/Wire.swift`, `Client.swift`, `Bindings.swift` | `wire.py` |
| `Sources/SuproWireKit/Model.swift` | `Model.js` (1:1, same function names) |
| `Sources/SuproWireKit/Preferences.swift` | `preferences.py` |
| `Sources/SuproWireKit/CaptureStore.swift`, `Sources/SuproWireMenu/Capture.swift` | `capture.py` |
| `Sources/SuproWireKit/Resources/i18n/*.json` | `i18n/*.json` |
| `Sources/SuproWireMenu/AppState.swift` | state of `BarWidget.qml`, `Questions.qml`, `Directory.qml`, `Composer.qml` |
| `Sources/SuproWireMenu/PanelView.swift` | layout of the QML views |
| `Tests/SuproWireKitTests/*` | `tests/test_wire.py`, `tests/model.mjs`, `tests/test_preferences.py`, `tests/integration.py` |
| `Sources/SuproWireKit/Update.swift`, `Sources/SuproWireMenu/Updater.swift`, `UpdateSystem.swift` | none, updates of this app |
| `Tests/SuproWireMenuTests/*` | none, checks `AppState.swift` and the updater with a simulated CLI and GitHub (macOS only) |

Current base: plugin **1.0.0** (`8cfa6cf`), SuproWire client **3.0.5**.

Both apps were compared for 1.0.0. Change these points in both:

- As in the plugin: the version check comes before everything else, even
  without a pairing database. Pre-releases after 3.0.0 are supported. The
  tooltip shows Shared or Private. The heading is **Questions**. Screen
  readers get the client's `next_step` for every local state. A `next_step`
  that is not text is left out. `error.permission` has the same text.
- The plugin follows this app after `428095c`: the label **Online (chat
  closed)**, no **Idle** or **Sleeping** on a closed chat, the texts
  `error.quota` and `pair`, and no group of automatic senders.
- `setupSteps` mentions both the name and the Shared address. No text may say
  that all mail for a closed chat waits. SuproWire 3.0 opens a closed Codex
  Desktop chat to answer.

## Invariants

- Treat all CLI output as untrusted data. Show it only as plain text
  (`Text(verbatim:)`, `NSTextField.stringValue`), sanitized as
  `display_text` and `clean` do. A computer name is cleaned as in the client
  (`ComputerName`). Never pass any of it to a shell, URL or path.
- Neither presence nor a preference creates a route. Only verified contacts
  or remote grants from the same owner can.
- If a send's confirmation is uncertain, retrying the unchanged draft
  reuses the same idempotency key.
- Closing the panel discards the draft unless a send is in flight. A refusal
  while the panel is closed keeps its localized receipt.
- Every CLI call passes the version check in `Client.requireSupported`. An
  older client is asked for `--version` and for nothing else. A request that
  can end without a CLI call checks the version too. If one request succeeds
  while another asks for the update, `AppState` switches between them without
  a pause.
- The panel shows the five states of `suprowire status --json`. The client's
  `next_step` is on the row for `needs_action` only. The tooltip and VoiceOver
  have it for every local state. Never derive another state.
- The icon shows the client in the color of the state. An unknown client has a
  dot. Only the name of another computer is below the address. The tooltip
  adds the client and project. VoiceOver reads the address, client, computer
  and state.
- Keep `NOTICE` and the README in step with the Codicons files in
  `Sources/SuproWireMenu/Resources/icons`. The app bundle includes `NOTICE`.
- Only the owner's chats on other computers name their computer. Never take
  `computer` from a local row or a contact in the same workspace.
- Activity from another computer needs an `activity_ttl` of 1 to 45 seconds.
  Drop it when that time is over.
- The app never pairs, moves or shares addresses and never opens
  credentials. Only the CLI does. The pairing database is opened read-only
  with `trusted_schema=OFF`.
- Sends accept a capture token only, never a path.
- The updater installs only what passes `UpdatePipeline.verify`: the checksum,
  an intact Developer ID signature of our team, the same bundle identifier,
  notarization, the signed version of the release and higher than the installed
  one, and formats that read the installed client. Nothing can turn a rule off.
  A failure installs nothing.
- The updater contacts only the hosts in `Release.allows` and builds every URL
  from the parsed version, never from GitHub's answer.
- The updater replaces the app in one step, only while automatic updates are on
  and `AppState.idle` holds, or after a click on the button. The previous
  version stays until the new one runs.
- The updater replaces only the bundle it started from, and puts back or
  removes only a bundle it recognizes by file, version and signature. It never
  touches a copy that someone else put in place.
- Installed apps depend on the format of a release: the tag `vX.Y.Z`,
  `SuproWire-X.Y.Z.zip` with `SuproWire.app`, `SHA256SUMS`, the team, the bundle
  identifier and the `SuproWire…` keys in `Info.plist`. Changing any of them
  stops their updates.
- `SuproWireKit` imports only Foundation and SQLite3 and must build on Linux.

## Compatibility checklist

For every plugin or client release:

1. Diff the plugin between the current base and the new tag. Port every
   change to `wire.py`, `Model.js`, `preferences.py`, `capture.py` and the
   QML state machines. Port the matching tests.
2. Copy new or changed i18n keys into both catalogs. Keep the macOS
   changes: "Ctrl + Enter" is "⌘↩", capture errors mention macOS
   permissions, `error.schema` says to update this app, and the tooltip
   mentions right-click or ⌥-click. `StringsTests` requires identical keys.
3. Check the pairing database schema in the client. Add a new schema
   version to `Compatibility.current` in `Update.swift` only after its columns
   are verified, and add a fixture to `WireTests`.
4. Check new CLI exit codes, especially the desktop rejections (20–27),
   and `schema` of `suprowire status --json`. `Compatibility.current` has the
   formats this app reads and its oldest client. Keep the `SuproWire…` keys in
   `Packaging/Info.plist` equal (`UpdateTests` compares them). The updater of
   older versions reads them to decide. If a client release changes a format,
   publish the app that reads both the old and the new one first. Copy `src/computer_names.json` of the client to
   `Tests/SuproWireKitTests/Fixtures`.
5. Update `SUPROWIRE_VERSION` in `.github/workflows/ci.yml`, run the
   integration tests against the new binaries and update the tested
   versions in `README.md`.
6. Run `swift build`, `swift test`, the Kit tests in Docker `swift:6.1`
   and `./scripts/bundle.sh`.
7. Run the app against a real pairing only in read-only ways (open,
   refresh, search). Test sends with the fake CLI or a loopback server.
8. Bump `VERSION` and update the differences listed below.
9. After CI passes on `main`, push an annotated tag `vX.Y.Z` with the
   release notes as its message. The release workflow signs, notarizes and
   publishes it. Do not push a tag without the owner's approval. Before a
   release made by hand, run `ReleaseTests` on `dist/` as in `README.md`.

## Differences from the plugin

- The Mac panel explains the online count. It labels workspaces with only
  the owner's addresses and offers setup help when there is no eligible
  local Shared sender. The hint never adds a contact or a route.
- Message length is counted in UTF-16 code units, as the plugin's
  JavaScript does, and checked again in the Kit.
- The client keeps the pairing database in WAL mode. The SQLite of macOS
  cannot open it read-only while no client process has it open, so
  `Bindings.read` then reads the unchanged file with `immutable=1`.
- The client is also looked up in `/opt/homebrew/bin` and `/usr/local/bin`,
  because apps started from Finder have a minimal PATH.
- Selection uses the Accessibility API instead of the Wayland primary selection.
- Large Retina regions are scaled down with ImageIO to fit 4 MiB instead of
  being refused.
- ⌘-click replaces the middle click. Right-click and ⌥-click open the search.
- The To and From pickers are native pop-up menus without a search field.
- Settings live in a window and in `UserDefaults`. The app adds "show count",
  an optional fixed shortcut (⌃⌥⌘W) and launch at login.
- Settings and Quit are in the panel's ⋯ menu.
- The draft has separate texts for an offline, a paused and a closed
  recipient. The plugin has one text for offline and paused.
- The app updates itself from GitHub releases. Omarchy updates the plugin.
- The update prompt adds an explanation and **Check again**.
- The client version is read again only when the client may have changed. The
  plugin reads it before every request.
- The client icons are bundled Codicons files. The plugin takes them from the
  Nerd Font of Omarchy, so it has no `NOTICE`.
