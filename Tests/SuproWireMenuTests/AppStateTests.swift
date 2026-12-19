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
