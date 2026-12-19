import Foundation

/// User settings, with the plugin's defaults and limits.
enum Settings {
    static var defaults: UserDefaults { .standard }

    static func register() {
        defaults.register(defaults: [
            "refreshSeconds": 60,
            "attentionSeconds": 10,
            "defaultSender": "",
            "showCount": true,
            "hotkeyEnabled": false,
            "automaticUpdates": true,
        ])
    }

    /// 0 means manual. The timer applies a 15-second minimum to positive values.
    static var refreshSeconds: Int { max(0, min(3600, defaults.integer(forKey: "refreshSeconds"))) }
    /// 0 means manual. The timer applies a 5-second minimum to positive values.
    static var attentionSeconds: Int { max(0, min(3600, defaults.integer(forKey: "attentionSeconds"))) }
    static var defaultSender: String { defaults.string(forKey: "defaultSender") ?? "" }
    static var showCount: Bool { defaults.bool(forKey: "showCount") }
    static var hotkeyEnabled: Bool { defaults.bool(forKey: "hotkeyEnabled") }
    static var automaticUpdates: Bool { defaults.bool(forKey: "automaticUpdates") }
}
