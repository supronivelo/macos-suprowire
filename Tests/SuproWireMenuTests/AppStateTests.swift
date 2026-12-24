import XCTest
@testable import SuproWireKit
@testable import SuproWireMenu

/// The state of the panel with a simulated CLI. Never runs the installed client.
@MainActor
final class AppStateTests: XCTestCase {
    private var root = ""

    override func setUp() async throws {
        root = NSTemporaryDirectory() + "suprowire-menu-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        SuproWireMenu.Settings.register()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    private func install(_ version: String) throws {
        let path = root + "/suprowire"
        try """
            #!/bin/sh
            echo "$*" >> "\(root)/log"
            case "$1" in
              --version) echo "suprowire \(version)" ;;
              questions) echo '{"questions":[]}' ;;
              *) exit 1 ;;
            esac

            """.write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o700)
    }

    private func commands() -> [String] {
        ((try? String(contentsOfFile: root + "/log", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func wait(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// Without a ledger the directory once succeeded while the questions asked
    /// for the update, and the two answers replaced each other without a pause.
    func testAnOlderClientWithoutAChatShowsTheUpdateAndStaysThere() throws {
        try install("2.4.2")
        let environment = SuproWireKit.Environment(
            variables: ["HOME": root, "PATH": root, "SUPROWIRE_STATE_DIR": root + "/state"],
            preferencesDirectory: root + "/preferences", temporaryDirectory: root)
        let state = AppState(wire: Wire(environment: environment), strings: Strings(language: "en"))
        var changes: [Bool] = []
        let watch = state.$outdated.dropFirst().sink { if $0 != changes.last ?? false { changes.append($0) } }
        defer { watch.cancel() }
        wait(20) { !changes.isEmpty }
        wait(1)
        XCTAssertEqual(changes, [true])
        state.open()
        wait(1)
        XCTAssertEqual(changes, [true])
        XCTAssertEqual(state.problem, "update_required")
        XCTAssertEqual(Set(commands()), ["--version"])

        // After the update the panel explains how to connect a chat.
        try install("3.0.0")
        state.refresh()
        wait(20) { !state.outdated && state.loaded && !state.statusRunning }
        wait(0.5)
        XCTAssertEqual(changes, [true, false])
        XCTAssertEqual(state.problem, "")
        XCTAssertTrue(state.loaded && state.agents.isEmpty)
        state.close()
    }

    // Wire runs these hooks on its directory workers.
    private nonisolated static func mockRemoteWorkspace(_ wire: Wire, root: String, visibility: String = "shared") {
        let main = Binding(agent: "alice/sw/mac", host: "codex", namespace: "sw", agentID: 1, namespaceID: 1,
                           profile: root + "/fake", generation: UUID().uuidString, pin: String(repeating: "a", count: 64))
        let row = StatusRow(agent: main.agent, client: main.host, state: "ready", local: true, sender: true,
                            pin: main.pin, visibility: visibility)
        let origins = Origins(values: [.text("sw"): .text("https://one.test")])
        wire.snapshotHook = { _ in (StatusSummary(agents: [row]), [main.agent: main], origins, [:]) }
        wire.contactsHook = { _, _ in
            Contacts((1...16).map { ("alice/sw/user\($0)", $0 == 16 ? "offline" : "online") })
        }
        wire.remoteContactsHook = { _, _ in
            (Contacts((1...4).map { ("alice/vv/chat\($0)", "online") } + [("alice/vv/mac", "online")]), false, 0)
        }
    }

    func testRemoteWorkspaceExplainsCountsAndKeepsReturnOnARecipient() throws {
        try install("3.0.5")
        let environment = SuproWireKit.Environment(
            variables: ["HOME": root, "PATH": root, "SUPROWIRE_STATE_DIR": root + "/state"],
            preferencesDirectory: root + "/preferences", temporaryDirectory: root)
        let wire = Wire(environment: environment)
        Self.mockRemoteWorkspace(wire, root: root)
        let state = AppState(wire: wire, strings: Strings(language: "cs"))
        state.open()
        defer { state.close() }
        wait(10) { state.loaded && !state.statusRunning }
        XCTAssertEqual(state.problem, "")
        XCTAssertEqual(state.ratio, "21/22")
        let vv = try XCTUnwrap(state.book.groups.first { $0.ns == "vv" })
        XCTAssertEqual(state.workspaceCount("vv", vv.online, vv.total), "Jen moje adresy · 5/5 online")
        XCTAssertEqual(state.workspaceCount("sw", 16, 17), "16/17 online")
        state.query = "bob/vv/code"
        XCTAssertTrue(state.listing.isEmpty)
        state.pick()
        XCTAssertFalse(state.composing)
        state.query = "vv"
        state.pick()
        XCTAssertEqual(state.recipient, "alice/vv/chat1")
        XCTAssertEqual(state.sources, ["alice/sw/mac"])
        state.back()
        wait(10) { !state.statusRunning }
        let guide = try XCTUnwrap(state.listing.first { if case .connect("vv") = $0 { return true }; return false })
        state.activate(guide)
        XCTAssertEqual(state.pairing, "vv")
        XCTAssertFalse(state.canSend)
        XCTAssertFalse(commands().contains { $0.hasPrefix("connect") || $0.hasPrefix("send") })

        state.back()
        wait(10) { !state.statusRunning }
        Self.mockRemoteWorkspace(wire, root: root, visibility: "private")
        state.refreshDirectory()
        wait(10) { !state.statusRunning }
        state.query = "mac"
        // The local Mac cannot send to itself. Setup comes before the other Mac.
        if case .connect("sw") = state.listing.first(where: \.selectable) {} else { XCTFail() }
        state.pick()
        XCTAssertEqual(state.recipient, "alice/vv/mac")
        XCTAssertEqual(state.sources, ["alice/sw/mac"])
    }

    func testTheTooltipShowsTheVisibilityAndTheAdvice() {
        let closed = StatusRow(agent: "bob/crm/docs", client: "claude", state: "online", nextStep: "Reopen this chat.",
                               project: "crm", local: true, visibility: "shared")
        let plain = StatusRow(agent: "bob/crm/qa", client: "codex", state: "offline", nextStep: "Start SuproWire there.",
                              visibility: "private")
        let book = Model.readDirectory(DirectoryResult(agents: [closed, plain], unavailable: 0, ambiguous: [], routes: [:],
                                                       presence: [:], remembered: [:], partial: false))
        func tooltip(_ agent: String, _ lang: String) -> [String] {
            let entry = book.entries[agent]!
            return AgentRowView.tooltip(entry, entry.row, Model.statusDetail(entry.row), "", Strings(language: lang))
                .components(separatedBy: "\n")
        }
        XCTAssertEqual(tooltip("bob/crm/docs", "en"), [
            "bob/crm/docs", "On this computer · Online (chat closed)", "Shared", "Claude Code · crm",
            "The chat is closed. SuproWire can open a closed Codex Desktop chat to answer. Other mail waits until the chat opens.",
            "Reopen this chat.", "No other local sender can reach this address."])
        XCTAssertEqual(tooltip("bob/crm/qa", "cs").dropFirst(2).first, "Soukromá")
        XCTAssertTrue(tooltip("bob/crm/qa", "cs").contains("Start SuproWire there."))
    }

    /// Only the line in the list cuts a long name.
    func testTheTooltipHasTheWholeComputerName() {
        let name = String(repeating: "👩\u{200d}💻", count: 20)
        let row = StatusRow(agent: "bob/crm/qa", client: "codex", state: "offline", computer: name)
        let book = Model.readDirectory(DirectoryResult(agents: [row], unavailable: 0, ambiguous: [], routes: [:],
                                                       presence: [:], remembered: [:], partial: false))
        let entry = book.entries["bob/crm/qa"]!
        XCTAssertTrue(AgentRowView.tooltip(entry, entry.row, "", "", Strings(language: "en"))
            .components(separatedBy: "\n").contains("Codex · " + name))
        XCTAssertEqual(name.count, 20)
    }
}
