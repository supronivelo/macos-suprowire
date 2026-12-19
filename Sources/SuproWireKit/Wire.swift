import Foundation

// MARK: - Results

public struct Question: Equatable, Sendable {
    public let id: String
    public let agent: String
    public let client: String
    public let project: String
    public let question: String
    /// Milliseconds since the epoch.
    public let createdAt: Int64
}

public struct AttentionResult: Equatable, Sendable {
    public let count: Int
    public let questions: [Question]
}

public struct ActivityReport: Equatable, Sendable {
    public let activity: String
    public let activityReason: String
}

/// One chat of `suprowire status --json`, filtered to known values.
public struct StatusRow: Equatable, Sendable {
    public var agent: String
    public var client: String
    public var state: String
    /// The client's advice for a state other than ready. English only.
    public var nextStep: String
    public var project: String
    public var local: Bool
    public var sender: Bool
    public var pin: String
    public var creationType: String?
    /// "shared" or "private".
    public var visibility: String?
    /// The other computer that runs the owner's chat. Never set for a local chat.
    public var computer: String?

    public init(agent: String, client: String = "unknown", state: String = "unknown",
                nextStep: String = "", project: String = "", local: Bool = false,
                sender: Bool = false, pin: String = "", creationType: String? = nil,
                visibility: String? = nil, computer: String? = nil) {
        self.agent = agent; self.client = client; self.state = state; self.nextStep = nextStep
        self.project = project; self.local = local; self.sender = sender; self.pin = pin
        self.creationType = creationType; self.visibility = visibility; self.computer = computer
    }

    var json: JSON {
        var pairs: [(String, JSON)] = [
            ("agent", .string(agent)), ("client", .string(client)), ("state", .string(state)),
            ("next_step", .string(nextStep)), ("project", .string(project)), ("local", .bool(local)),
            ("sender", .bool(sender)), ("pin", .string(pin)),
        ]
        if let creationType { pairs.append(("creation_type", .string(creationType))) }
        if let visibility { pairs.append(("visibility", .string(visibility))) }
        if let computer { pairs.append(("computer", .string(computer))) }
        return .dict(pairs)
    }
}

public struct StatusSummary: Equatable, Sendable {
    public var agents: [StatusRow]
    public var unavailable: Int
    public var ambiguous: [String]

    public init(agents: [StatusRow], unavailable: Int = 0, ambiguous: [String] = []) {
        self.agents = agents; self.unavailable = unavailable; self.ambiguous = ambiguous
    }
}

/// One verified directory for both the tooltip and the panel.
public struct DirectoryResult: Equatable, Sendable {
    public var agents: [StatusRow]
    public var unavailable: Int
    public var ambiguous: [String]
    /// Sender reference → verified contacts, in the CLI's order.
    public var routes: [String: [String]]
    public var presence: [String: String]
    /// Namespace → the last successful sender reference.
    public var remembered: [String: String]
    public var partial: Bool
    /// Sender reference → own addresses in other workspaces.
    public var remote: [String: [String]]?
    public var folded: [String: Bool]?
    public var activities: [String: String]?
    public var validForMs: [String: Int]?
    public var labels: [String: ContactLabel]?
}

/// Whether a contact is Codex or Claude. Only the owner's own remote
/// addresses name their computer.
public struct ContactLabel: Equatable, Sendable {
    public var client: String?
    public var computer: String?

    public init(client: String? = nil, computer: String? = nil) {
        self.client = client; self.computer = computer
    }

    var isEmpty: Bool { client == nil && computer == nil }

    var json: JSON {
        var pairs: [(String, JSON)] = []
        if let client { pairs.append(("client", .string(client))) }
        if let computer { pairs.append(("computer", .string(computer))) }
        return .dict(pairs)
    }
}

/// Insertion-ordered string-keyed map, like a Python dict.
struct Ordered<Value> {
    private(set) var keys: [String] = []
    private(set) var values: [String: Value] = [:]

    subscript(key: String) -> Value? {
        get { values[key] }
        set {
            if let newValue {
                if values.updateValue(newValue, forKey: key) == nil { keys.append(key) }
            } else if values.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    var isEmpty: Bool { keys.isEmpty }
    var count: Int { keys.count }
    var pairs: [(String, Value)] { keys.map { ($0, values[$0]!) } }
    func contains(_ key: String) -> Bool { values[key] != nil }

    mutating func setDefault(_ key: String, _ value: Value) -> Value {
        if let existing = values[key] { return existing }
        self[key] = value
        return value
    }
}

/// Verified contacts. Optional reports and labels are not part of routing or presence.
public struct Contacts: Sendable {
    /// Contact → "online", "offline" or nil for an unknown status.
    var found = Ordered<String?>()
    var reports: [String: Shared] = [:]
    var labels: [String: ContactLabel] = [:]

    public init() {}

    public init(_ pairs: [(String, String?)]) {
        for (k, v) in pairs { found[k] = .some(v) }
    }

    public var addresses: [String] { found.keys }
    public func contains(_ agent: String) -> Bool { found.contains(agent) }
}

extension Ordered: Sendable where Value: Sendable {}

struct Shared: Equatable, Sendable {
    let state: String
    let ttl: Int64
}

// MARK: - Wire

/// A port of the plugin's `wire.py` bridge: the only code that talks to the
/// CLI and the pairing ledger. Output is untrusted until it passes these checks.
public final class Wire: @unchecked Sendable {
    /// The five states people see. Anything else is shown as unknown.
    public static let states = ["ready", "online", "offline", "paused", "needs_action"]
    public static let activities = ["working", "idle", "sleeping", "waiting", "problem"]
    public static let reasons = ["thread_unavailable", "model_error", "host_unavailable", "approval", "input", "not_loaded"]

    public let client: Client
    public let preferences: Preferences
    public let captures: CaptureStore
    public var environment: Environment { client.environment }

    public var directoryWorkers = 4
    public var directoryProfiles = 64
    public var directorySeconds: Double = 6
    public var contactSeconds: Double = 3

    // Test seams, like `patch.object(wire, ...)` in the plugin's tests.
    var snapshotHook: ((_ withOrigins: Bool) throws -> (StatusSummary, [String: Binding?], Origins?, [String: Shared]))?
    var contactsHook: ((Binding, Double) throws -> Contacts)?
    var remoteContactsHook: ((Binding, Double) throws -> (Contacts, Bool, Int))?
    var screenshotHook: ((String) throws -> String)?

    public init(client: Client, preferences: Preferences, captures: CaptureStore) {
        self.client = client
        self.preferences = preferences
        self.captures = captures
    }

    public convenience init(environment: Environment = .current) {
        self.init(client: Client(environment: environment), preferences: Preferences(environment: environment),
                  captures: CaptureStore(environment: environment))
    }

    var databaseExists: Bool { FileManager.default.fileExists(atPath: environment.database) }

    // MARK: Text

    /// Keep comparisons like "< 5" intact. The UI renders these strings as plain text.
    public static func displayText(_ value: JSON?) throws -> String {
        guard let text = value?.string else { throw WireError("failed") }
        return PyText.strip(PyText.filter(PyText.collapse(text), PyText.isPrintable))
    }

    public static func ownRemote(_ main: Binding, _ target: String?) -> Bool {
        guard let target, Address.valid(target) else { return false }
        return Address.namespace(target) != main.namespace && Address.owner(target) == Address.owner(main.agent)
    }

    // MARK: Questions

    /// The CLI owns the durable queue. Never consult a server or a pairing profile.
    public func attention(details: Bool) throws -> AttentionResult {
        guard let list = try client.client(["questions", "list"], timeout: 3)["questions"]?.array,
              list.count <= maxRows else { throw WireError("failed") }
        var questions: [Question] = []
        var seen = Set<String>()
        for row in list {
            guard let object = row.object, let id = object["id"]?.string, Address.uuid(id), !seen.contains(id)
            else { throw WireError("failed") }
            seen.insert(id)
            let host = object["client"]?.string
            guard Address.valid(object["agent"]), host == "codex" || host == "claude" else { throw WireError("failed") }
            guard let created = object["created_at"]?.int, created > 0, created <= 253_402_300_799_999 else {
                throw WireError("failed")
            }
            let project = PyText.baseName(try Wire.displayText(object["project"]))
            let question = try Wire.displayText(object["question"])
            try require(!question.isEmpty)
            // A closed panel only needs the count. Keep paths, links and session IDs out of the UI.
            if details {
                questions.append(Question(id: id, agent: object["agent"]!.string!, client: host!,
                                          project: PyText.prefix(project, 80),
                                          question: PyText.prefix(question, 1024), createdAt: created))
            }
        }
        questions = questions.enumerated().sorted {
            ($0.element.createdAt, $0.offset) < ($1.element.createdAt, $1.offset)
        }.map(\.element)
        return AttentionResult(count: list.count, questions: questions)
    }

    public func openQuestion(_ id: String) throws -> Bool {
        try require(Address.uuid(id), "invalid")
        // The CLI resolves the local destination. Never accept a command, URL or path here.
        guard let opened = try client.client(["questions", "open", id], timeout: 5)["opened"]?.bool else {
            throw WireError("failed")
        }
        return opened
    }

    // MARK: Activity

    /// Join local observations to the exact pairing, never just a display name.
    public func activity() throws -> [String: ActivityReport] {
        try client.requireSupported()
        guard databaseExists else { return [:] }
        guard let rows = try client.client(["activity"], timeout: 3)["bindings"]?.array, rows.count <= maxRows else {
            throw WireError("failed")
        }
        let ledger = try Bindings.read(environment)
        var reports: [String: ActivityReport] = [:]
        for row in rows {
            guard let object = row.object, let agent = object["agent"]?.string, Address.valid(agent) else {
                throw WireError("failed")
            }
            guard let main = ledger.main(agent), !ledger.isAmbiguous(Address.namespace(agent)),
                  object["generation"]?.string == main.generation, object["client"]?.string == main.host else {
                continue
            }
            try require(reports[main.pin] == nil)
            let state = object["activity"]?.string ?? ""
            let reason = object["activity_reason"]?.string ?? ""
            reports[main.pin] = ActivityReport(
                activity: Wire.activities.contains(state) ? state : "unknown",
                activityReason: Wire.reasons.contains(reason) ? reason : "unknown")
        }
        return reports
    }

    static func shared(_ row: JSONObject) -> Shared? {
        if row["state"]?.string == "online", let state = row["activity"]?.string, activities.contains(state),
           let ttl = row["activity_ttl"]?.int, (1...45).contains(ttl) {
            return Shared(state: state, ttl: ttl)
        }
        return nil
    }

    /// The name of another computer, or nil if nothing readable is left.
    static func computer(_ row: JSONObject) -> String? {
        guard row["computer"]?.string != nil, let text = try? displayText(row["computer"]) else { return nil }
        let name = PyText.prefix(text, 64)
        return name.isEmpty ? nil : name
    }

    static func label(_ row: JSONObject, remote: Bool) -> ContactLabel {
        let client = row["client"]?.string
        return ContactLabel(client: client == "codex" || client == "claude" ? client : nil,
                            computer: remote ? computer(row) : nil)
    }

    // MARK: Status

    func snapshot(withOrigins: Bool, collectReports: Bool)
        throws -> (StatusSummary, [String: Binding?], Origins?, [String: Shared]) {
        if let snapshotHook { return try snapshotHook(withOrigins) }
        // Without a ledger no command follows, so ask for the update here.
        try client.requireSupported()
        guard databaseExists else { return (StatusSummary(agents: []), [:], withOrigins ? Origins() : nil, [:]) }
        let overview = try client.client(["status", "--json"])
        try require(overview["schema"] == .int(3), "schema")
        let unavailableValue = overview["unavailable_accounts"] ?? .int(0)
        guard let unavailable = unavailableValue.int, (0...Int64(maxRows)).contains(unavailable) else {
            throw WireError("failed")
        }
        guard let rows = overview["chats"]?.array, rows.count <= maxRows else { throw WireError("failed") }
        var ledger = try Bindings.read(environment, withOrigins: withOrigins)
        // Status can predate our read transaction. The CLI marks workspaces
        // shared by multiple organizations with a server on every affected row.
        var objects: [(String, JSONObject)] = []
        for row in rows {
            guard let object = row.object, let agent = object["agent"]?.string, Address.valid(agent) else {
                throw WireError("failed")
            }
            if object.has("server") { ledger.ambiguous.insert(.text(Address.namespace(agent))) }
            objects.append((agent, object))
        }
        var agents: [StatusRow] = []
        var seen = Set<String>()
        var reports: [String: Shared] = [:]
        for (agent, row) in objects {
            if ledger.isAmbiguous(Address.namespace(agent)) { continue }
            try require(!seen.contains(agent))
            seen.insert(agent)
            var host = row["client"]?.string ?? ""
            if host != "codex" && host != "claude" { host = "unknown" }
            var state = row["state"]?.string ?? ""
            if !Wire.states.contains(state) { state = "unknown" }
            // The only free text from the CLI in the directory. Show it as plain text.
            let step = state != "ready" && state != "unknown" && row["next_step"]?.string != nil
                ? PyText.prefix(try Wire.displayText(row["next_step"]), 400) : ""
            let rawProject = row["project"]?.string
            let local = rawProject != nil && row.has("current")
            let project = local
                ? PyText.filter(PyText.prefix(rawProject!, 80)) { PyText.isPrintable($0) && !"<>&".unicodeScalars.contains($0) }
                : ""
            let main = ledger.main(agent)
            let eligible = local && main != nil && host == main!.host
            var item = StatusRow(agent: agent, client: host, state: state, nextStep: step, project: project,
                                 local: local, sender: eligible, pin: eligible ? main!.pin : "")
            if let origin = row["creation_type"]?.string, ["manual", "generated"].contains(origin) {
                item.creationType = origin
            }
            if let visibility = row["visibility"]?.string, ["private", "shared"].contains(visibility) {
                item.visibility = visibility
            }
            // Only the owner's chats on other computers name their computer.
            if !local { item.computer = Wire.computer(row) }
            if !local, collectReports, let report = Wire.shared(row) { reports[agent] = report }
            agents.append(item)
        }
        let hidden = ledger.ambiguousNames.filter(Address.isName).sorted()
        var mains: [String: Binding?] = [:]
        var invalid = 0
        for (key, value) in ledger.mains {
            if let text = key.text { mains[text] = value } else { invalid += 1; mains["\u{0}\(invalid)"] = .some(nil) }
        }
        return (StatusSummary(agents: agents, unavailable: Int(unavailable), ambiguous: hidden),
                mains, ledger.origins, reports)
    }

    public func status() throws -> StatusSummary {
        try snapshot(withOrigins: false, collectReports: false).0
    }

    // MARK: Senders and contacts

    /// Resolve `agent@pin` to its current pairing. With `remote`, also check
    /// that the destination is the same owner's address in another workspace
    /// of the same organization.
    public func sender(_ reference: String, remote: String? = nil) throws -> Binding {
        let parts = reference.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let agent = String(parts[0])
        let pin: String? = parts.count == 2 ? String(parts[1]) : nil
        try require(Address.valid(agent), "sender")
        let ledger = try Bindings.read(environment, withOrigins: remote != nil)
        try require(!ledger.isAmbiguous(Address.namespace(agent)), "ambiguous")
        guard let main = ledger.main(agent), pin == nil || pin == main.pin else { throw WireError("sender") }
        if let remote {
            try require(pin != nil && Wire.ownRemote(main, remote), "recipient")
            let ns = Address.namespace(remote)
            let origins = ledger.origins ?? Origins()
            try require(origins.count <= maxRows, "ambiguous")
            guard let origin = origins.get(main.namespace) else { throw WireError("failed") }
            try require(origin.truthy && !ledger.isAmbiguous(ns) && (origins.get(ns) ?? origin) == origin, "ambiguous")
        }
        return main
    }

    public func contacts(_ main: Binding, timeout: Double = 12) throws -> Contacts {
        if let contactsHook { return try contactsHook(main, timeout) }
        let identity = try client.client(["--profile", main.profile, "contacts"], timeout: timeout)
        return try Wire.checkedContacts(main, identity, remote: false)
    }

    public func remoteContacts(_ main: Binding, timeout: Double = 12) throws -> (Contacts, Bool, Int) {
        if let remoteContactsHook { return try remoteContactsHook(main, timeout) }
        let identity = try client.client(["desktop", main.generation, "contacts"], timeout: timeout)
        guard let truncated = identity["truncated"]?.bool else { throw WireError("failed") }
        let hiddenValue = identity["hidden"] ?? .int(0)
        guard let hidden = hiddenValue.int, (0...Int64(maxRows)).contains(hidden) else { throw WireError("failed") }
        return (try Wire.checkedContacts(main, identity, remote: true), truncated, Int(hidden))
    }

    public func contactList(_ reference: String) throws -> [String] {
        try client.requireSupported()
        return try contacts(sender(reference)).addresses
    }

    static func checkedContacts(_ main: Binding, _ identity: JSONObject, remote: Bool) throws -> Contacts {
        try require(identity["agent"] == .string(main.agent), "sender")
        try require(identity["namespace"] == .string(main.namespace), "sender")
        try require(identity["agent_id"] == .int(main.agentID), "sender")
        try require(identity["namespace_id"] == .int(main.namespaceID), "sender")
        guard let rows = identity["contacts"]?.array, rows.count <= maxRows else { throw WireError("failed") }
        var result = Contacts()
        for row in rows {
            guard let object = row.object else { throw WireError("failed") }
            let target = object["agent"]?.string
            if remote {
                try require(ownRemote(main, target))
            } else {
                try require(Address.valid(target ?? "") && Address.namespace(target!) == main.namespace
                            && target != main.agent)
            }
            let state = object["state"]?.string
            // Older servers return only the address. Missing presence never blocks a send.
            let presence: String? = state == "online" || state == "offline" ? state : nil
            let report = shared(object)
            let label = label(object, remote: remote)
            if result.found.contains(target!) {
                // Keep one verified route. Conflicting observations are unknown,
                // even if a third copy repeats the original state.
                if result.found[target!]! != presence { result.found[target!] = .some(nil) }
                if result.reports[target!] != report { result.reports[target!] = nil }
                if result.labels[target!] != label { result.labels[target!] = nil }
                continue
            }
            result.found[target!] = .some(presence)
            if let report { result.reports[target!] = report }
            if !label.isEmpty { result.labels[target!] = label }
        }
        return result
    }

    // MARK: Directory

    /// Fetch one verified directory for both the tooltip and the panel.
    public func directory() throws -> DirectoryResult {
        let started = Date().timeIntervalSinceReferenceDate
        let (summary, mains, originsOpt, reports) = try snapshot(withOrigins: true, collectReports: true)
        var origins = originsOpt ?? Origins()
        var reportOrder = Ordered<Shared>()
        for agent in summary.agents.map(\.agent) where reports[agent] != nil { reportOrder[agent] = reports[agent] }
        let senders: [Binding] = summary.agents.filter(\.sender).compactMap { mains[$0.agent] ?? nil }
        var routes = Ordered<[String]>()
        var remote = Ordered<[String]>()
        var presence = Ordered<String>()
        var remembered = Ordered<String>()
        var labels = Ordered<ContactLabel>()
        var partial = summary.unavailable != 0 || mains.values.contains { $0 == nil }
            || senders.count > directoryProfiles
        let initial = JSON.dict([
            ("agents", .array(summary.agents.map(\.json))), ("unavailable", .int(Int64(summary.unavailable))),
            ("ambiguous", .strings(summary.ambiguous)), ("routes", .dict([])), ("presence", .dict([])),
            ("remembered", .dict([])), ("partial", .bool(false)),
        ])
        var remaining = maxJSON - initial.compactLength - 1024
        let deadline = Date().timeIntervalSinceReferenceDate + directorySeconds
        let contactSeconds = self.contactSeconds

        func lookup<T>(_ main: Binding, _ method: (Binding, Double) throws -> T) -> T? {
            let left = deadline - Date().timeIntervalSinceReferenceDate
            if left <= 0 { return nil }
            return try? method(main, min(left, contactSeconds))
        }

        func record(remoteTable: Bool, _ ref: String, _ found: Ordered<String?>, _ source: Contacts) {
            // Charge for whole routes and only for newly reported statuses and preferences.
            let targets = found.keys
            var added = Ordered<String>()
            for (agent, state) in found.pairs {
                if let state, !presence.contains(agent) { added[agent] = state }
            }
            let spaces: [String] = remoteTable
                ? Array(Set(targets.map(Address.namespace))).sorted() : [Address.namespace(ref)]
            var saved = Ordered<String>()
            for ns in spaces where !remembered.contains(ns) && preferences.matches(ns, ref) { saved[ns] = ref }
            let table = remoteTable ? remote : routes
            var size = JSON.dict([(ref, .strings(targets))]).compactLength - 2 + (table.isEmpty ? 0 : 1)
            if !added.isEmpty {
                size += JSON.dict(added.pairs.map { ($0.0, .string($0.1)) }).compactLength - 2 + (presence.isEmpty ? 0 : 1)
            }
            if !saved.isEmpty {
                size += JSON.dict(saved.pairs.map { ($0.0, .string($0.1)) }).compactLength - 2 + (remembered.isEmpty ? 0 : 1)
            }
            if size > remaining {
                partial = true
                return
            }
            remaining -= size
            if remoteTable { remote[ref] = targets } else { routes[ref] = targets }
            for agent in added.keys {
                if let detail = source.reports[agent] { _ = reportOrder.setDefault(agent, detail) }
                if let label = source.labels[agent] { _ = labels.setDefault(agent, label) }
            }
            for (k, v) in added.pairs { presence[k] = v }
            for (k, v) in saved.pairs { remembered[k] = v }
        }

        // Local contacts get first use of the shared time and response budgets.
        let batch = Array(senders.prefix(directoryProfiles))
        let local = boundedMap(batch, workers: directoryWorkers) { main in lookup(main, self.contacts) }
        for (main, found) in zip(batch, local) {
            guard let found else {
                partial = true
                continue
            }
            record(remoteTable: false, main.agent + "@" + main.pin, found.found, found)
        }

        // The same recipient name can occur in two organizations, even when
        // neither workspace has a local profile. Collect both before publishing.
        let reachable = !routes.isEmpty && origins.count <= maxRows
            && deadline > Date().timeIntervalSinceReferenceDate
        // Never use a partial organization index to resolve remote recipients.
        if !routes.isEmpty && !reachable { partial = true }
        var ambiguous = summary.ambiguous
        if reachable {
            let native = Set(routes.pairs.flatMap(\.1))
            var hidden = Set(summary.ambiguous)
            let localSpaces = Set(origins.values.keys)
            var incomplete: [String: Set<SQLValue?>] = [:]
            var truncatedRefs = Set<String>()
            var pending = Ordered<Contacts>()
            let refs = routes.keys
            let sources = refs.map { mains[String($0.split(separator: "@")[0])]!! }
            let answers = boundedMap(sources, workers: directoryWorkers) { main in lookup(main, self.remoteContacts) }
            for (ref, answer) in zip(refs, answers) {
                guard let (found, truncated, skipped) = answer else {
                    partial = true
                    continue
                }
                if skipped != 0 { partial = true }
                if truncated {
                    truncatedRefs.insert(ref)
                    partial = true
                }
                guard let origin = origins.get(Address.namespace(ref)), origin.truthy else {
                    partial = true
                    continue
                }
                for target in found.addresses {
                    let ns = Address.namespace(target)
                    if let existing = origins.values[.text(ns)] {
                        if existing != origin { hidden.insert(ns) }
                    } else {
                        origins.values[.text(ns)] = origin
                    }
                }
                pending[ref] = found
            }
            // Make remote-only conflicts visible even when all lookups succeeded.
            for main in senders {
                let ref = main.agent + "@" + main.pin
                if !pending.contains(ref) || truncatedRefs.contains(ref) {
                    incomplete[Address.owner(main.agent), default: []].insert(origins.get(main.namespace))
                }
            }
            let notices = Array(hidden.sorted().prefix(maxRows))
            let cost = JSON.strings(notices).compactLength
            if cost <= remaining {
                ambiguous = notices
                remaining -= cost
            } else {
                partial = true
            }
            for (ref, found) in pending.pairs {
                let own = origins.get(Address.namespace(ref))
                let otherUnknown = (incomplete[Address.owner(ref)] ?? []).subtracting([own])
                var extra = Ordered<String?>()
                for (agent, state) in found.found.pairs
                where !native.contains(agent) && !hidden.contains(Address.namespace(agent))
                    && (otherUnknown.isEmpty || localSpaces.contains(.text(Address.namespace(agent)))) {
                    extra[agent] = .some(state)
                }
                if !extra.isEmpty { record(remoteTable: true, ref, extra, found) }
            }
        }

        var result = DirectoryResult(
            agents: summary.agents, unavailable: summary.unavailable, ambiguous: ambiguous,
            routes: routes.values, presence: presence.values, remembered: remembered.values, partial: partial)
        if !remote.isEmpty { result.remote = remote.values }
        // Never displace a contact or reveal a workspace absent from this directory.
        var spaces = Set(summary.agents.map { Address.namespace($0.agent) })
        for targets in remote.values.values { spaces.formUnion(targets.map(Address.namespace)) }
        let folded = preferences.loadFolds(spaces.sorted())
        let foldCost = JSON.dict(folded.sorted { $0.key < $1.key }.map { ($0.key, .bool($0.value)) }).compactLength
        if foldCost <= remaining {
            result.folded = folded
            remaining -= foldCost
        }
        // Labels only decorate listed contacts. Drop them all rather than some.
        let labelCost = JSON.dict([("labels", .dict(labels.pairs.map { ($0.0, $0.1.json) }))]).compactLength
        if !labels.isEmpty && labelCost <= remaining {
            result.labels = labels.values
            remaining -= labelCost
        }
        // Discount the entire lookup duration. Activity is disposable and must
        // never take space away from valid recipients, preferences or routes.
        let elapsed = Date().timeIntervalSinceReferenceDate - started
        var signals = Ordered<String>()
        var deadlines = Ordered<Int>()
        for (target, report) in reportOrder.pairs {
            let ms = Int((Double(report.ttl) - elapsed) * 1000)
            if ms > 0 {
                signals[target] = report.state
                deadlines[target] = ms
            }
        }
        let extra = JSON.dict([
            ("activities", .dict(signals.pairs.map { ($0.0, .string($0.1)) })),
            ("validForMs", .dict(deadlines.pairs.map { ($0.0, .int(Int64($0.1))) })),
        ])
        if !signals.isEmpty && extra.compactLength <= remaining {
            result.activities = signals.values
            result.validForMs = deadlines.values
        }
        return result
    }

    // MARK: Send

    /// Send one message. The text travels on stdin and never in an argument.
    /// A failed receipt after submission is `uncertain`, not a failure.
    public func send(_ reference: String, to target: String, key: String, body: [UInt8],
                     screenshot: String? = nil) throws -> String {
        try require(Address.uuid(key), "invalid")
        try require(Address.valid(target), "recipient")
        try require(body.count <= 64000, "message")
        guard let text = String(bytes: body, encoding: .utf8) else { throw WireError("message") }
        let hasContent = !PyText.strip(text).isEmpty || (screenshot != nil && text.isEmpty)
        try require(text.utf16.count <= 16000 && !text.unicodeScalars.contains("\0") && hasContent, "message")
        let remote: String? = Address.namespace(reference) != Address.namespace(target) ? target : nil
        // An older client also has an older ledger. Ask for the update first.
        try client.requireSupported()
        let main = try sender(reference, remote: remote)
        var args: [String]
        if let remote {
            try require(try remoteContacts(main).0.contains(remote), "recipient")
            args = ["desktop", main.generation, "send", target, "--from", main.agent]
        } else {
            try require(try contacts(main).contains(target), "recipient")
            args = ["--profile", main.profile, "send", target]
        }
        args += ["--idempotency-key", key]
        if let screenshot {
            do {
                args += ["--file", try (screenshotHook ?? captures.screenshotPath)(screenshot)]
            } catch {
                throw WireError("screenshot")
            }
        }
        try require(try sender(reference, remote: remote) == main, "sender")
        do {
            let result = try client.client(args, body: body, timeout: 35)
            guard let message = result["message"]?.object, Address.uuid(message["id"]) else { throw WireError() }
            try require(message["recipient"]?.string == target)
            // Every message leaves from the selected main address, also to another workspace.
            try require(message["sender"]?.string == main.agent)
            if remote != nil { try require(result["source"]?.string == main.agent) }
            preferences.remember(Address.namespace(target), main.agent + "@" + main.pin)
            return message["id"]!.string!
        } catch let error as WireError where error.rejected {
            throw error
        } catch {
            // A failed receipt is not evidence that the server discarded the message.
            throw WireError("uncertain")
        }
    }

    // MARK: Delivery

    /// saved → delivered → read → replied, for the exact message.
    public func delivery(_ reference: String, message id: String, remote: String? = nil) throws -> String {
        try require(Address.uuid(id), "invalid")
        try client.requireSupported()
        let main = try sender(reference, remote: remote)
        let data: JSONObject
        if let remote {
            data = try client.client(["desktop", main.generation, "delivery", id])
            try require(data["recipient"]?.string == remote)
        } else {
            data = try client.client(["--profile", main.profile, "delivery", id])
        }
        try require(data["message_id"]?.string == id)
        for (field, stage) in [("reply_in_thread_at", "replied"), ("read_at", "read"),
                               ("delivered_at", "delivered"), ("created_at", "saved")] {
            guard let stamp = data[field], stamp != .null else { continue }
            guard let text = stamp.string, text.utf16.count <= 40, ISOStamp.hasZone(text) else {
                throw WireError("failed")
            }
            return stage
        }
        throw WireError("failed")
    }
}

/// Hands a value to a worker thread whose access the caller serializes.
private struct Unchecked<V>: @unchecked Sendable {
    let value: V
    init(_ value: V) { self.value = value }
}

private final class MapBox<R>: @unchecked Sendable {
    var results: [R?]
    var next = 0
    let lock = NSLock()
    init(_ n: Int) { results = Array(repeating: nil, count: n) }
}

/// Run `body` over `items` on at most `workers` threads, keeping the order.
func boundedMap<T, R>(_ items: [T], workers: Int, _ body: @escaping (T) -> R) -> [R] {
    if items.isEmpty { return [] }
    let box = MapBox<R>(items.count)
    let work = Unchecked(body)
    let input = Unchecked(items)
    let group = DispatchGroup()
    let count = min(workers, items.count)
    for _ in 0..<count {
        group.enter()
        let thread = Thread {
            while true {
                box.lock.lock()
                let i = box.next
                box.next += 1
                box.lock.unlock()
                if i >= input.value.count { break }
                let value = work.value(input.value[i])
                box.lock.lock()
                box.results[i] = value
                box.lock.unlock()
            }
            group.leave()
        }
        thread.start()
    }
    group.wait()
    return box.results.map { $0! }
}

/// `datetime.fromisoformat(stamp).tzinfo` is not None.
enum ISOStamp {
    static func hasZone(_ text: String) -> Bool {
        let s = Array(text.utf8)
        var i = 0
        func digits(_ n: Int) -> Int? {
            guard i + n <= s.count, s[i..<i + n].allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
            defer { i += n }
            return Int(String(decoding: s[i..<i + n], as: UTF8.self))
        }
        func take(_ c: UInt8) -> Bool {
            if i < s.count, s[i] == c { i += 1; return true }
            return false
        }
        guard let _ = digits(4), take(0x2d), let month = digits(2), take(0x2d), let day = digits(2),
              (1...12).contains(month), (1...31).contains(day) else { return false }
        guard i < s.count, s[i] == 0x54 || s[i] == 0x20 else { return false }
        i += 1
        guard let hour = digits(2), hour < 24 else { return false }
        if take(0x3a) {
            guard let minute = digits(2), minute < 60 else { return false }
            if take(0x3a) {
                guard let second = digits(2), second < 60 else { return false }
                if take(0x2e) || take(0x2c) {
                    let start = i
                    while i < s.count, (0x30...0x39).contains(s[i]) { i += 1 }
                    guard (1...9).contains(i - start) else { return false }
                }
            }
        }
        if take(0x5a) { return i == s.count }
        guard i < s.count, s[i] == 0x2b || s[i] == 0x2d else { return false }
        i += 1
        guard let offsetHours = digits(2), offsetHours < 24 else { return false }
        _ = take(0x3a)
        guard let offsetMinutes = digits(2), offsetMinutes < 60 else { return false }
        if take(0x3a) {
            guard let _ = digits(2) else { return false }
            if take(0x2e) {
                let start = i
                while i < s.count, (0x30...0x39).contains(s[i]) { i += 1 }
                guard i > start else { return false }
            }
        }
        return i == s.count
    }
}
