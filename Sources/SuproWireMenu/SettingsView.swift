import AppKit
import ServiceManagement
import SuproWireKit
import SwiftUI

/// The plugin's settings, plus the macOS-only shortcut and login item.
struct SettingsView: View {
    let strings: Strings
    let senders: [String]
    let version: String
    @AppStorage("refreshSeconds") private var refresh = 60
    @AppStorage("attentionSeconds") private var attention = 10
    @AppStorage("defaultSender") private var sender = ""
    @AppStorage("showCount") private var showCount = true
    @AppStorage("hotkeyEnabled") private var hotkey = false
    @AppStorage("automaticUpdates") private var updates = true
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var loginFailed = false

    var body: some View {
        let t = strings
        Form {
            Section {
                Stepper(value: clamped($refresh), in: 0...3600, step: 15) {
                    LabeledContent(t.t("settings.refresh")) {
                        TextField("", value: clamped($refresh), format: .number).frame(width: 64)
                    }
                }
                Text(verbatim: t.t("settings.refreshHint")).font(.caption).foregroundStyle(.secondary)
                Stepper(value: clamped($attention), in: 0...3600, step: 5) {
                    LabeledContent(t.t("settings.attention")) {
                        TextField("", value: clamped($attention), format: .number).frame(width: 64)
                    }
                }
                Text(verbatim: t.t("settings.attentionHint")).font(.caption).foregroundStyle(.secondary)
            }
            Section {
                // A preference only orders verified senders. It never creates a route.
                Picker(t.t("settings.sender"), selection: $sender) {
                    Text(verbatim: "—").tag("")
                    ForEach(options, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                Toggle(t.t("settings.showCount"), isOn: $showCount)
                Toggle(t.t("settings.hotkey"), isOn: $hotkey)
                Toggle(t.t("settings.login"), isOn: SwiftUI.Binding(get: { login }, set: { setLogin($0) }))
                if loginFailed {
                    Text(verbatim: t.t("settings.loginFailed")).font(.caption).foregroundStyle(.orange)
                }
            }
            if !version.isEmpty {
                Section {
                    Toggle(t.t("settings.updates"), isOn: $updates)
                    Text(verbatim: t.t("settings.updatesHint")).font(.caption).foregroundStyle(.secondary)
                    LabeledContent(t.t("settings.version")) { Text(verbatim: version) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize()
    }

    private var options: [String] {
        var list = senders
        if !sender.isEmpty && !list.contains(sender) { list.insert(sender, at: 0) }
        return list
    }

    private func clamped(_ binding: SwiftUI.Binding<Int>) -> SwiftUI.Binding<Int> {
        SwiftUI.Binding(get: { max(0, min(3600, binding.wrappedValue)) },
                set: { binding.wrappedValue = max(0, min(3600, $0)) })
    }

    private func setLogin(_ value: Bool) {
        do {
            if value { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginFailed = false
        } catch {
            loginFailed = true
        }
        login = SMAppService.mainApp.status == .enabled
    }
}
