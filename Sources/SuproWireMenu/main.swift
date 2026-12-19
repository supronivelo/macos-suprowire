import AppKit
import Carbon.HIToolbox
import Combine
import SuproWireKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var state: AppState!
    private var status: StatusController!
    private var updater: Updater?
    private var updates: Set<AnyCancellable> = []
    private var settingsWindow: NSWindow?
    private var hotkey: EventHotKeyRef?
    private var hotkeyHandler: EventHandlerRef?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Settings.register()
        NSApp.setActivationPolicy(.accessory)
        // Apps started from Finder get a minimal PATH. Also look where Homebrew installs.
        let environment = SuproWireKit.Environment(variables: ProcessInfo.processInfo.environment,
                                                   extraSearchPaths: ["/opt/homebrew/bin", "/usr/local/bin"])
        state = AppState(wire: Wire(environment: environment), strings: Strings())
        updater = Updater(bundle: .main, wire: state.wire)
        status = StatusController(state: state, updater: updater)
        status.openSettings = { [weak self] in self?.showSettings() }
        if let updater { connect(updater) }

        // Leftover region captures are pruned when the next one starts. Also prune at launch.
        let captures = state.captures
        DispatchQueue.global(qos: .utility).async {
            if let root = try? captures.root() { captures.prune(root) }
        }

        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenLocked),
                                name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(screenUnlocked),
                                name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(screenLocked),
                              name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenUnlocked),
                              name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged),
                                               name: UserDefaults.didChangeNotification, object: nil)
        updateHotkey()
    }

    private func connect(_ updater: Updater) {
        updater.isFree = { [weak self] in self?.state.free ?? false }
        updater.isIdle = { [weak self] in
            guard let self else { return false }
            return self.state.idle && self.settingsWindow?.isVisible != true
        }
        updater.onRestart = { [weak self] restarting in
            guard let self else { return }
            if restarting && self.state.opened { self.state.close() }
            self.state.restarting = restarting
        }
        updater.isPaused = { [weak self] in self?.state.locked ?? true }
        state.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let updater = self.updater else { return }
                let needed = self.state.problem == "schema"
                if updater.needed != needed { updater.needed = needed }
                updater.installWhenIdle()
            }
            .store(in: &updates)
        state.$opened.dropFirst().removeDuplicates()
            .sink { [weak self] opened in if !opened { self?.updater?.panelClosed() } }
            .store(in: &updates)
        updater.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Never leave a captured region behind.
        if !state.token.isEmpty { state.captures.discard(state.token) }
    }

    @objc private func screenLocked() { state.setLocked(true) }
    @objc private func screenUnlocked() { state.setLocked(false) }
    @objc private func defaultsChanged() {
        updateHotkey()
        updater?.settingsChanged()
    }

    /// An update may have waited for the settings. The window is still visible here.
    @objc private func settingsClosed() {
        DispatchQueue.main.async { [weak self] in self?.updater?.installWhenIdle() }
    }

    // MARK: URL scheme

    /// `suprowire-menu://open|close|toggle|compose|refresh`. Nothing else is accepted,
    /// and a URL never carries a message, a recipient or a path.
    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: text), url.scheme?.lowercased() == "suprowire-menu" else { return }
        let action = (url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased()
        switch action {
        case "open": state.open()
        case "close": state.close()
        case "toggle": state.toggle()
        case "compose": state.compose()
        case "refresh": state.refresh()
        default: break
        }
    }

    // MARK: Hotkey

    private func updateHotkey() {
        let enabled = Settings.hotkeyEnabled
        if enabled && hotkey == nil {
            installHandler()
            let id = EventHotKeyID(signature: OSType(0x5357_5752), id: 1) // "SWWR"
            let modifiers = UInt32(controlKey | optionKey | cmdKey)
            RegisterEventHotKey(UInt32(kVK_ANSI_W), modifiers, id, GetApplicationEventTarget(), 0, &hotkey)
        } else if !enabled, let hotkey {
            UnregisterEventHotKey(hotkey)
            self.hotkey = nil
        }
    }

    private func installHandler() {
        if hotkeyHandler != nil { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    (NSApp.delegate as? AppDelegate)?.state.compose()
                }
            }
            return noErr
        }, 1, &spec, nil, &hotkeyHandler)
    }

    // MARK: Settings

    private func showSettings() {
        if settingsWindow == nil {
            let senders = state.agents.filter { $0.sender && !Model.senderKey($0).isEmpty }.map(\.agent)
            let view = SettingsView(strings: state.strings, senders: senders, version: updater?.version.description ?? "")
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = state.strings.t("settings.title")
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
            NotificationCenter.default.addObserver(self, selector: #selector(settingsClosed),
                                                   name: NSWindow.willCloseNotification, object: window)
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}

let application = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
application.delegate = delegate
application.run()
