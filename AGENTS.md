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

Current base: plugin **1.0.0** (`428095c`), SuproWire client **3.0.0**.

## Invariants

- Treat all CLI output as untrusted data. Show it only as plain text
  (`Text(verbatim:)`, `NSTextField.stringValue`), sanitized as
  `display_text` and `clean` do. Never pass it to a shell, URL or path.
- Neither presence nor a preference creates a route. Only verified contacts
  or remote grants from the same owner can.
- If a send's confirmation is uncertain, retrying the unchanged draft
  reuses the same idempotency key.
- Closing the panel discards the draft unless a send is in flight. A refusal
  while the panel is closed keeps its localized receipt.
- Every CLI call passes the version check in `Client.requireSupported`. An
  older client is asked for `--version` and for nothing else.
- The panel shows the five states of `suprowire status --json`. The client's
  `next_step` is on the row for `needs_action` and in the tooltip for the
  other states. Never derive another state.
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
   version to `Bindings.swift` only after its columns are verified, and
   add a fixture to `WireTests`.
4. Check new CLI exit codes, especially the desktop rejections (20–27),
   `schema` of `suprowire status --json` in `Wire.swift` and
   `Client.minimumVersion`.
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
   publishes it. Do not push a tag without the owner's approval.

## Differences from the plugin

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
- The client icons are bundled Codicons files. The plugin takes them from the
  Nerd Font of Omarchy, so it has no `NOTICE`.
