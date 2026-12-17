import Foundation

/// A directory row as the UI sees it. Data from the client is never
/// interpreted as markup or a command.
public struct AgentRow: Equatable, Sendable {
    public var agent: String
    public var client: String?
    public var state: String?
    public var route: String?
    public var project: String?
    public var local = false
    public var sender = false
    public var pin: String?
    public var creationType: String?
    /// A contact reached through a verified route in the same namespace.
    public var team = false
    /// The owner's address in another workspace, reached through a Cloud grant.
    public var remote = false
    public var activity: String?
    public var activityReason: String?

    public init(agent: String, client: String? = nil, state: String? = nil, route: String? = nil,
                project: String? = nil, local: Bool = false, sender: Bool = false, pin: String? = nil,
                creationType: String? = nil, team: Bool = false, remote: Bool = false,
                activity: String? = nil, activityReason: String? = nil) {
        self.agent = agent; self.client = client; self.state = state; self.route = route
        self.project = project; self.local = local; self.sender = sender; self.pin = pin
        self.creationType = creationType; self.team = team; self.remote = remote
        self.activity = activity; self.activityReason = activityReason
    }

    public init(_ row: StatusRow) {
        self.init(agent: row.agent, client: row.client, state: row.state, route: row.route,
                  project: row.project, local: row.local, sender: row.sender, pin: row.pin,
                  creationType: row.creationType)
    }
}

public final class Entry: @unchecked Sendable {
    public internal(set) var row: AgentRow
    public let ns: String
    public internal(set) var sources: [String] = []
    public let agent: String
    public internal(set) var kind = "other"
    public internal(set) var search = ""

    init(row: AgentRow, ns: String) {
        self.row = row
        self.ns = ns
        self.agent = row.agent
    }
}

public final class Group: @unchecked Sendable {
    public let ns: String
    public internal(set) var people: [Entry] = []
    public internal(set) var senders = 0
    public internal(set) var reachable = false
    public internal(set) var online = 0
    public internal(set) var total = 0

    init(ns: String) { self.ns = ns }
}

public struct Book: @unchecked Sendable {
    public let agents: [AgentRow]
    public let groups: [Group]
    public let entries: [String: Entry]
    public let choices: [String]
    public let online: Int
    public let total: Int
    public let localOnline: Int
    public let localTotal: Int
}

public enum ListingItem: @unchecked Sendable {
    case namespace(ns: String, online: Int, total: Int, collapsed: Bool)
    case section(section: String, ns: String, foldKey: String, total: Int, collapsed: Bool)
    case person(Entry)
    case connect(ns: String)

    public var selectable: Bool {
        switch self {
        case .connect: return true
        case .person(let entry): return !entry.sources.isEmpty
        default: return false
        }
    }

    public var agent: String? {
        if case .person(let entry) = self { return entry.agent }
        return nil
    }
}

/// A 1:1 port of the plugin's `Model.js`.
public enum Model {
    public static let sections = ["local", "other", "team", "automatic"]

    public static func address(_ value: String?) -> Bool { value.map(Address.valid) ?? false }
    public static func namespaceOf(_ agent: String) -> String { Address.namespace(agent) }

    /// Keep the panel usable even when many organizations share namespace names.
    public static func hiddenNames(_ names: [String]?) -> String {
        guard let names else { return "" }
        let valid = names.prefix(512).filter(Address.isName)
        return valid.prefix(3).joined(separator: ", ") + (valid.count > 3 ? ", …" : "")
    }

    /// Strip control, bidirectional and markup characters, then keep 100 UTF-16 units.
    public static func clean(_ value: String?) -> String {
        guard let value else { return "" }
        let kept = value.unicodeScalars.filter { s in
            let v = s.value
            return !(v <= 0x1f || (0x7f...0x9f).contains(v) || (0x202a...0x202e).contains(v)
                     || (0x2066...0x2069).contains(v) || v == 0x3c || v == 0x3e)
        }
        var view = String.UnicodeScalarView()
        var units = 0
        for s in kept {
            let width = s.value > 0xffff ? 2 : 1
            if units + width > 100 { break }
            units += width
            view.append(s)
        }
        return String(view)
    }

    public static func ready(_ row: AgentRow) -> Bool {
        row.state == "online" && (row.route == "queue_ready" || row.route == "desktop_ready")
    }

    public static func connected(_ row: AgentRow) -> Bool {
        row.state == "online" || row.state == "replies_only"
    }

    public static func status(_ row: AgentRow) -> String {
        if connected(row) { return "online" }
        if row.state == "paused" { return "paused" }
        if ["connecting", "reconnecting", "waiting"].contains(row.state ?? "") { return "connecting" }
        if ["offline", "off", "disabled", "registered", "missing_codex", "codex_unavailable"].contains(row.state ?? "") {
            return "offline"
        }
        return "unknown"
    }

    /// Absolute expiry times for shared remote activity.
    public static func deadlines(_ durations: [String: Int]?, now: Double) -> [String: Double] {
        var expiry: [String: Double] = [:]
        for (agent, ms) in durations ?? [:] where Address.valid(agent) && ms > 0 && ms <= 45000 {
            expiry[agent] = now + Double(ms)
        }
        return expiry
    }

    /// An old pin cannot update a replacement chat with the same address.
    public static func withActivity(_ row: AgentRow, _ byPin: [String: ActivityReport]?,
                                    _ until: [String: Double]? = nil, _ now: Double = 0) -> AgentRow {
        if !row.local, row.activity != nil, !(row.activity ?? "").isEmpty, let until {
            let expiry = until[row.agent]
            if !(expiry.map { $0 > now && $0 <= now + 45000 } ?? false) {
                var copy = row
                copy.activity = "unknown"
                return copy
            }
        }
        guard row.local, let pin = row.pin, !pin.isEmpty, let report = byPin?[pin] else { return row }
        var copy = row
        copy.activity = report.activity
        copy.activityReason = report.activityReason.isEmpty ? nil : report.activityReason
        return copy
    }

    public static func knownActivity(_ value: String?) -> Bool {
        ["working", "idle", "sleeping", "waiting", "problem"].contains(value ?? "")
    }

    /// A receiver connection and a running model are independent signals. A missing
    /// activity report says nothing about whether the agent can take more work.
    public static func activity(_ row: AgentRow) -> String {
        if !connected(row) { return "" }
        return knownActivity(row.activity) ? row.activity! : "unknown"
    }

    public static func activityKey(_ row: AgentRow) -> String {
        let signal = activity(row)
        if !row.local && signal == "waiting" { return "activity.waitingRemote" }
        return signal.isEmpty ? "" : "activity." + signal
    }

    public static func activityReason(_ row: AgentRow) -> String {
        if !row.local { return "" }
        let reason = row.activityReason ?? ""
        switch activity(row) {
        case "problem": return ["model_error", "thread_unavailable", "host_unavailable"].contains(reason) ? reason : ""
        case "waiting": return ["input", "approval"].contains(reason) ? reason : ""
        case "unknown": return reason == "not_loaded" ? reason : reason == "host_unavailable" ? "signal_unavailable" : ""
        default: return ""
        }
    }

    /// Keep the receiver's diagnostic state separate from the connection label.
    public static func statusDetail(_ row: AgentRow) -> String {
        if row.team || row.remote { return row.state == "unknown" ? "unavailable" : "" }
        if row.local && row.state == "online" {
            // A cached route check can predate the latest host observation.
            if row.route == "desktop_blocked" {
                return ["working", "waiting", "idle"].contains(activity(row)) ? "" : "desktop_blocked"
            }
            if activity(row) == "problem" && ["thread_unavailable", "host_unavailable"].contains(activityReason(row)) {
                return ""
            }
            return ready(row) ? "ready" : "unverified"
        }
        let details = ["replies_only", "off", "disabled", "registered", "reconnecting", "waiting",
                       "uncertain", "missing_codex", "codex_unavailable"]
        return details.contains(row.state ?? "") ? row.state! : ""
    }

    public static func senderKey(_ row: AgentRow?) -> String {
        guard let row, row.sender, row.local, Address.valid(row.agent), let pin = row.pin else { return "" }
        let bytes = Array(pin.utf8)
        guard (8...128).contains(bytes.count), bytes.allSatisfy({
            (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0)
                || $0 == 0x5f || $0 == 0x2d
        }) else { return "" }
        return row.agent + "@" + pin
    }

    public static func find(_ rows: [AgentRow], _ agent: String) -> AgentRow? {
        rows.first { $0.agent == agent }
    }

    public static func allowed(_ contacts: [String?]?, _ sender: String) -> [String] {
        guard let contacts else { return [] }
        return contacts.prefix(512).compactMap { $0 }.filter {
            Address.valid($0) && $0 != sender && namespaceOf($0) == namespaceOf(sender)
        }
    }

    public static func ownRemote(_ sender: String?, _ target: String?) -> Bool {
        guard let sender, let target, Address.valid(sender), Address.valid(target) else { return false }
        return namespaceOf(sender) != namespaceOf(target) && Address.owner(sender) == Address.owner(target)
    }

    public static func deliveryArgs(_ ref: String, _ mid: String, _ target: String?) -> (ref: String, mid: String, remote: String?) {
        let sender = String(ref.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        return (ref, mid, ownRemote(sender, target) ? target : nil)
    }

    /// Keep a confirmed refusal when the draft closes before the response arrives.
    public static func failedReceipt(_ error: String?) -> String {
        let known = ["sender_unavailable", "quota", "read_only", "permission", "recipient",
                     "rejected", "check_failed", "receiver_upgrade", "version_check", "version_required",
                     "sender", "ambiguous", "screenshot", "message", "missing", "schema"]
        guard let error, known.contains(error) else { return "uncertain" }
        return "error." + error
    }

    public static func readDirectory(_ data: DirectoryResult?) -> Book {
        guard let data else { return directory([]) }
        let agents = data.agents.filter { Address.valid($0.agent) }.map(AgentRow.init)
        return directory(agents, data.routes.mapValues { $0.map(Optional.some) },
                         data.presence, data.remote?.mapValues { $0.map(Optional.some) }, data.activities)
    }

    /// A direct contact can be another address of the same owner. Only compare
    /// owners within the verified routes for this entry, never across servers.
    public static func agentKind(_ entry: Entry) -> String {
        if entry.row.local { return "local" }
        if !entry.row.team { return "other" }
        let owner = Address.owner(entry.agent)
        return entry.sources.contains { Address.owner($0) == owner } ? "other" : "team"
    }

    /// Presence describes an existing contact. It can never create a route.
    public static func directory(_ agents: [AgentRow], _ routes: [String: [String?]]? = nil,
                                 _ presence: [String: String]? = nil, _ remote: [String: [String?]]? = nil,
                                 _ activities: [String: String]? = nil) -> Book {
        var groups: [Group] = []
        var byNamespace: [String: Group] = [:]
        var entries: [String: Entry] = [:]
        var choices: [String] = []
        var localOnline = 0, localTotal = 0

        @discardableResult
        func add(_ original: AgentRow) -> Entry {
            var row = original
            // Shared activity is optional and can only decorate an existing online
            // address. Rebuilding without a current report clears any previous signal.
            if !row.local {
                let signal = row.state == "online" ? activities?[row.agent] : nil
                let shared = knownActivity(signal)
                if shared || row.activity != nil || row.activityReason != nil {
                    row.activityReason = nil
                    row.activity = shared ? signal : nil
                }
            }
            let ns = namespaceOf(row.agent)
            let group: Group
            if let existing = byNamespace[ns] {
                group = existing
            } else {
                group = Group(ns: ns)
                byNamespace[ns] = group
                groups.append(group)
            }
            // Older servers can list a contact without reporting its connection.
            if !(row.team || row.remote) || row.state != "unknown" { group.total += 1 }
            if connected(row) { group.online += 1 }
            if row.local {
                localTotal += 1
                if connected(row) { localOnline += 1 }
            }
            if !senderKey(row).isEmpty { group.senders += 1 }
            let entry = Entry(row: row, ns: ns)
            group.people.append(entry)
            entries[row.agent] = entry
            return entry
        }

        func link(_ row: AgentRow, _ target: String, across: Bool) {
            let state = presence?[target]
            // Preserve the richer status of our own receiver when it is also a contact.
            let entry = entries[target] ?? add(AgentRow(
                agent: target, state: state == "online" || state == "offline" ? state : "unknown",
                team: !across, remote: across))
            if across {
                if entry.row.creationType == "automatic" || entry.row.state == "replies_only" { return }
                if let first = entry.sources.first, namespaceOf(first) == entry.ns { return }
            }
            if !entry.sources.contains(row.agent) { entry.sources.append(row.agent) }
            byNamespace[entry.ns]!.reachable = true
        }

        for row in agents where Address.valid(row.agent) && entries[row.agent] == nil { add(row) }
        for row in agents {
            let key = senderKey(row)
            guard !key.isEmpty, let routes else { continue }
            for target in allowed(routes[key], row.agent) { link(row, target, across: false) }
        }
        // Only a separate Cloud grant can add remote destinations. Prefer direct contacts.
        for row in agents {
            let key = senderKey(row)
            guard !key.isEmpty, let targets = remote?[key] else { continue }
            if row.creationType == "automatic" || row.state == "replies_only" { continue }
            for target in targets.prefix(512) {
                if let target, ownRemote(row.agent, target) { link(row, target, across: true) }
            }
        }
        // A stable sort, as Array.prototype.sort is.
        groups = groups.enumerated().sorted { a, b in
            let ka = (a.element.senders > 0 ? 0 : 1, a.element.online > 0 ? 0 : 1, a.offset)
            let kb = (b.element.senders > 0 ? 0 : 1, b.element.online > 0 ? 0 : 1, b.offset)
            return ka < kb
        }.map(\.element)
        var online = 0, total = 0
        for group in groups {
            online += group.online
            total += group.total
            for person in group.people {
                person.kind = agentKind(person)
                if !person.sources.isEmpty { choices.append(person.agent) }
                let short = shortAddress(person.agent)
                let client = person.row.client == "claude" ? "claude code" : (person.row.client ?? "")
                person.search = [person.agent, short, group.ns, person.row.project ?? "", client]
                    .joined(separator: " ").lowercased()
            }
        }
        return Book(agents: agents, groups: groups, entries: entries, choices: choices, online: online,
                    total: total, localOnline: localOnline, localTotal: localTotal)
    }

    /// `agent.replace(/\/[^/]+\//, "/")`.
    static func shortAddress(_ agent: String) -> String {
        let parts = agent.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return agent }
        return ([parts[0]] + parts[2...]).joined(separator: "/")
    }

    public static func listing(_ groups: [Group], _ query: String, _ folded: [String: Bool],
                               _ labels: [String: String]? = nil) -> [ListingItem] {
        var result: [ListingItem] = []
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for group in groups {
            var bySection: [String: [Entry]] = ["local": [], "other": [], "team": [], "automatic": []]
            for person in group.people {
                let section = person.row.creationType == "automatic" ? "automatic" : person.kind
                if q.isEmpty || person.search.contains(q) || (labels?[section]?.lowercased().contains(q) ?? false) {
                    bySection[section, default: []].append(person)
                }
            }
            if !bySection.values.contains(where: { !$0.isEmpty }) { continue }
            let ns = group.ns
            let needsSender = group.senders == 0 && !group.reachable
            let collapsed = q.isEmpty && (folded[ns] ?? (group.online == 0 && needsSender))
            result.append(.namespace(ns: ns, online: group.online, total: group.total, collapsed: collapsed))
            if collapsed { continue }
            for section in sections {
                let people = bySection[section] ?? []
                if people.isEmpty { continue }
                let foldKey = section + "/" + ns
                let hidden = q.isEmpty && (folded[foldKey] ?? (section == "automatic"))
                result.append(.section(section: section, ns: ns, foldKey: foldKey, total: people.count, collapsed: hidden))
                if !hidden { result += people.map(ListingItem.person) }
            }
            if needsSender { result.append(.connect(ns: ns)) }
        }
        return result
    }

    /// Neither a familiar address nor a preference grants permission to send.
    /// In a tie, leave From empty and offer the eligible identities explicitly.
    public static func suggest(_ agents: [AgentRow], _ sources: [String], _ remembered: String?, _ preferred: String) -> String {
        if sources.count == 1 { return sources[0] }
        let candidates = agents.filter { sources.contains($0.agent) }
        if let remembered, let last = candidates.first(where: { senderKey($0) == remembered }) { return last.agent }
        let verified = candidates.filter(ready)
        if let configured = find(verified, preferred) { return configured.agent }
        return verified.count == 1 ? verified[0].agent : ""
    }

    /// A UUID per logical send. Retrying an unchanged draft reuses the same key.
    public static func requestId() -> String { UUID().uuidString.lowercased() }
}
