import Foundation
import XCTest
@testable import SuproWireKit

/// A port of the plugin's `tests/test_preferences.py`.
final class PreferencesTests: XCTestCase {
    var temp: TempDir!
    var preferences: Preferences!

    override func setUp() {
        temp = TempDir()
        preferences = Preferences(directory: temp.real + "/SuproWire")
    }

    override func tearDown() { temp = nil }

    func mode(_ path: String) -> mode_t {
        var info = stat()
        lstat(path, &info)
        return info.st_mode & 0o777
    }

    func testNamespaceAndPairingBoundaries() throws {
        let original = "alice/shop/code@original"
        XCTAssertFalse(preferences.matches("shop", original))
        preferences.remember("shop", original)
        XCTAssertTrue(preferences.matches("shop", original))
        XCTAssertFalse(preferences.matches("shop", "alice/shop/code@replaced"))
        XCTAssertFalse(preferences.matches("studio", original))
        let path = preferences.location("shop")
        XCTAssertEqual(mode(path) & 0o077, 0)
        XCTAssertEqual(mode(preferences.directory), 0o700)
        XCTAssertFalse(try String(contentsOfFile: path, encoding: .utf8).contains("alice"))
        XCTAssertFalse((path as NSString).lastPathComponent.contains("shop"))
        preferences.remember("shop", "alice/shop/review@paired")
        XCTAssertFalse(preferences.matches("shop", original))
    }

    func testNonPrivateOrUnwritableLocationDoesNotAffectDelivery() throws {
        let folder = preferences.directory
        mkdir(folder, 0o755)
        chmod(folder, 0o755)
        preferences.remember("shop", "ref")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [])
        rmdir(folder)
        FileManager.default.createFile(atPath: folder, contents: Data())
        preferences.remember("shop", "ref")
        XCTAssertFalse(preferences.matches("shop", "ref"))
    }

    func save(_ text: String) -> Bool {
        (try? preferences.saveFolds(json: Data(text.utf8))) != nil
    }

    func testFoldRoundTripAndPrivacy() throws {
        XCTAssertEqual(preferences.loadFolds(["shop"]), [:])
        var selected = ["shop": false, "local/shop": true, "other/shop": false, "team/shop": true, "automatic/shop": false]
        XCTAssertTrue(save(dumps(selected)))
        XCTAssertEqual(mode(preferences.directory) & 0o077, 0)
        XCTAssertEqual(mode(preferences.foldsPath), 0o600)
        XCTAssertFalse(try String(contentsOfFile: preferences.foldsPath, encoding: .utf8).contains("shop"))
        XCTAssertTrue(save(dumps(["local/shop": false, "studio": true])))
        selected["local/shop"] = false
        XCTAssertEqual(preferences.loadFolds(["shop", "absent"]), selected)
        let namespaces = (0..<600).map { "space\($0)" } + ["studio"]
        XCTAssertEqual(preferences.loadFolds(namespaces), ["studio": true])
    }

    func testInvalidFoldsLeaveSavedPreferencesIntact() throws {
        try preferences.saveFolds([("shop", true)])
        for invalid in ["[]", "{\"shop\":1}", "{\"shop\":null}", "{\"team/shop/alice\":true}", "{\"alice/shop\":true}",
                        "{\"other/\":false}", "{\"\(String(repeating: "a", count: 33))\":true}", "{\"../shop\":false}",
                        "oops", String(repeating: " ", count: Preferences.maxBytes) + "{}"] {
            XCTAssertFalse(save(invalid), invalid)
        }
        XCTAssertEqual(preferences.loadFolds(["team/shop"]), [:])
        XCTAssertEqual(preferences.loadFolds(["shop"]), ["shop": true])
    }

    func testNonPrivateFoldsAreNotUsed() throws {
        let folder = preferences.directory
        mkdir(folder, 0o700)
        let path = preferences.foldsPath
        symlink(folder + "/other", path)
        XCTAssertEqual(preferences.loadFolds(["shop"]), [:])
        XCTAssertFalse(save("{\"shop\":true}"))
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
        unlink(path)
        chmod(folder, 0o755)
        XCTAssertFalse(save("{\"shop\":true}"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [])
    }

    func testBadSavedFoldsNeverReachTheUI() throws {
        try preferences.saveFolds([("shop", true)])
        for payload in ["oops", "{\"shop\":true}", String(repeating: " ", count: Preferences.maxBytes) + "{}",
                        "{\"\(Preferences.fingerprint("shop"))\":1}"] {
            try payload.write(toFile: preferences.foldsPath, atomically: false, encoding: .utf8)
            XCTAssertEqual(preferences.loadFolds(["shop"]), [:])
        }
    }

    func testOnlyTheMostRecentChoicesAreKept() throws {
        preferences.maxFolds = 2
        try preferences.saveFolds([("shop", true), ("team/shop", true)])
        try preferences.saveFolds([("shop", false), ("lab", true)])
        XCTAssertEqual(preferences.loadFolds(["shop", "lab"]), ["shop": false, "lab": true])
    }

    func testFailedReplacePreservesPreviousFolds() throws {
        try preferences.saveFolds([("shop", true)])
        preferences.renameHook = { _, _ in -1 }
        XCTAssertThrowsError(try preferences.saveFolds([("shop", false)]))
        preferences.renameHook = nil
        XCTAssertEqual(preferences.loadFolds(["shop"]), ["shop": true])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: preferences.directory), ["folds.json"])
    }
}
