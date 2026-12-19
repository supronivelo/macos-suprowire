import Foundation
import XCTest
@testable import SuproWireKit

let PIXEL = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

/// Token validation, size limits and pruning, as in the plugin's `test_capture.py`.
final class CaptureTests: XCTestCase {
    var temp: TempDir!
    var store: CaptureStore!

    override func setUp() {
        temp = TempDir()
        store = CaptureStore(environment: Environment(variables: [:], temporaryDirectory: temp.real))
    }

    override func tearDown() { temp = nil }

    func mode(_ path: String) -> mode_t {
        var info = stat()
        lstat(path, &info)
        return info.st_mode & 0o777
    }

    func testRegionLifecycle() throws {
        let (token, folder) = try store.reserve()
        XCTAssertNotNil(token.range(of: "^[a-f0-9]{32}$", options: .regularExpression))
        XCTAssertEqual(mode(folder), 0o700)
        try store.store(PIXEL, token: token)
        let path = try store.screenshotPath(token)
        XCTAssertEqual(path, folder + "/region.png")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), PIXEL)
        XCTAssertEqual(mode(path), 0o600)
        XCTAssertEqual(mode(try store.root()), 0o700)
        for _ in 0..<2 { XCTAssertNoThrow(try store.discardChecked(token)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        XCTAssertThrowsError(try store.screenshotPath(token))
    }

    func testInvalidAndOversizedCapturesAreDiscarded() throws {
        var (token, _) = try store.reserve()
        XCTAssertThrowsError(try store.store(Data("not a PNG".utf8), token: token)) {
            XCTAssertEqual($0 as? CaptureError, CaptureError("capture_failed"))
        }
        (token, _) = try store.reserve()
        let big = Data(CaptureStore.png) + Data(count: CaptureStore.maxPNG)
        XCTAssertThrowsError(try store.store(big, token: token)) {
            XCTAssertEqual($0 as? CaptureError, CaptureError("too_large"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: try store.root()), [])
    }

    func testPathEscapeLinksAndCleanup() throws {
        let token = String(repeating: "b", count: 32)
        let outside = temp.touch("region.png", contents: PIXEL)
        let folder = try store.root() + "/" + token
        symlink(temp.real, folder)
        for bad in [token, "../", outside, "", String(repeating: "A", count: 32)] {
            XCTAssertThrowsError(try store.screenshotPath(bad))
            XCTAssertThrowsError(try store.discardChecked(bad)) {
                XCTAssertEqual($0 as? CaptureError, CaptureError("invalid_capture"))
            }
        }
        unlink(folder)
        mkdir(folder, 0o700)
        let path = folder + "/region.png"
        symlink(outside, path)
        XCTAssertThrowsError(try store.screenshotPath(token))
        unlink(path)
        link(outside, path)
        XCTAssertThrowsError(try store.screenshotPath(token))
        var times = [timespec(tv_sec: 1, tv_nsec: 0), timespec(tv_sec: 1, tv_nsec: 0)]
        utimensat(AT_FDCWD, folder, &times, 0)
        store.prune(try store.root())
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: outside)), PIXEL)
    }

    func testPruneKeepsRecentCaptures() throws {
        let (token, folder) = try store.reserve()
        try store.store(PIXEL, token: token)
        store.prune(try store.root())
        XCTAssertNoThrow(try store.screenshotPath(token))
        store.prune(try store.root(), now: Date().addingTimeInterval(3601))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
    }

    func testNonPrivateTemporaryDirectory() throws {
        chmod(temp.real, 0o755)
        XCTAssertThrowsError(try store.reserve()) {
            XCTAssertEqual($0 as? CaptureError, CaptureError("invalid_capture"))
        }
        chmod(temp.real, 0o700)
    }

    func testTextLimits() throws {
        XCTAssertEqual(try CaptureStore.checkText("výběr"), "výběr")
        XCTAssertEqual(try CaptureStore.checkText("<img src=x> \"quoted\""), "<img src=x> \"quoted\"")
        for (text, expected): (String?, String) in [(nil, "no_text"), ("", "no_text"), (" \n", "no_text"),
                                                    ("a\0b", "no_text"), (String(repeating: "x", count: 16001), "too_large"),
                                                    (String(repeating: "😀", count: 8001), "too_large")] {
            XCTAssertThrowsError(try CaptureStore.checkText(text)) {
                XCTAssertEqual($0 as? CaptureError, CaptureError(expected))
            }
        }
        XCTAssertNoThrow(try CaptureStore.checkText(String(repeating: "x", count: 16000)))
    }
}

final class StringsTests: XCTestCase {
    func testTranslationCatalogsHaveIdenticalKeys() {
        let en = Strings.catalog("en"), cs = Strings.catalog("cs")
        XCTAssertGreaterThan(en.count, 100)
        XCTAssertEqual(Set(en.keys), Set(cs.keys))
    }

    func testPlaceholdersMatchAcrossLanguages() {
        let en = Strings.catalog("en"), cs = Strings.catalog("cs")
        func markers(_ s: String) -> [String] {
            let regex = try! NSRegularExpression(pattern: "%[0-9]")
            return regex.matches(in: s, range: NSRange(s.startIndex..., in: s)).map { (s as NSString).substring(with: $0.range) }.sorted()
        }
        for key in en.keys { XCTAssertEqual(markers(en[key]!), markers(cs[key]!), key) }
    }

    func testMacOSWording() {
        let en = Strings(language: "en")
        XCTAssertTrue(en.t("send").contains("⌘↩"))
        XCTAssertFalse(en.t("error.schema").contains("Omarchy"))
        XCTAssertTrue(en.t("error.capture_failed").contains("Screen Recording"))
        XCTAssertTrue(en.t("error.accessibility").contains("Accessibility"))
        for lang in Strings.languages {
            for (key, value) in Strings.catalog(lang) {
                XCTAssertFalse(value.contains("Ctrl"), key)
                XCTAssertFalse(value.contains("wl-clipboard"), key)
            }
        }
    }

    func testTextsUseTheVocabularyOfSuproWire3() {
        let retired = ["en": ["namespace", "device", "attention", "decision", "automatic", "invitation"],
                       "cs": ["namespace", "zařízení", "automatick", "pozvánk", "rozhodnut"]]
        for lang in Strings.languages {
            for (key, value) in Strings.catalog(lang) {
                for word in retired[lang]! { XCTAssertFalse(value.lowercased().contains(word), "\(lang) \(key): \(value)") }
            }
        }
        XCTAssertEqual(Strings(language: "en").t("pending", "2"), "Questions · 2")
        XCTAssertEqual(Strings(language: "cs").t("pending", "2"), "Otázky · 2")
        // SuproWire 3.0 opens a closed Codex Desktop chat itself.
        for lang in Strings.languages {
            for key in ["waiting.closed", "state.closed"] { XCTAssertTrue(Strings.catalog(lang)[key]!.contains("Codex Desktop")) }
        }
        XCTAssertEqual(Strings(language: "en").t("error.update_required"), "Update SuproWire to 3.0")
        XCTAssertEqual(Strings(language: "cs").t("error.update_required"), "Aktualizuj SuproWire na 3.0")
    }

    func testSubstitutionAndFallback() {
        let cs = Strings(language: "cs")
        XCTAssertEqual(cs.t("tooltip", "3/4", "1/1"), "SuproWire · 3/4 online\nNa tomto počítači 1/1\nPravým tlačítkem nebo s ⌥ hledat")
        XCTAssertEqual(cs.t("receipt.saved", "bob/shop/api"), "✓  bob/shop/api · Uloženo na serveru")
        XCTAssertEqual(cs.t("error.nope", fallback: cs.t("error.failed")), cs.t("error.failed"))
        XCTAssertEqual(Strings.substitute("%2 then %1", ["a", "b"]), "b then a")
        XCTAssertEqual(Strings.substitute("%1", ["%2", "x"]), "x")
        XCTAssertEqual(Strings(language: "de").language, "en")
        XCTAssertEqual(Strings.preferredLanguage(["de-DE", "cs-CZ", "en"]), "cs")
        XCTAssertEqual(Strings.preferredLanguage(["fr"]), "en")
    }
}

final class PrimitiveTests: XCTestCase {
    func testSHA256() {
        XCTAssertEqual(SHA256.hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256.hex(String(repeating: "a", count: 1000)),
                       "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    func testJSONTypesStayDistinct() throws {
        let value = try JSON.parse("{\"a\":1,\"b\":1.0,\"c\":true,\"d\":null,\"e\":\"\\ud83d\\ude00\",\"a\":2}")
        XCTAssertEqual(value["a"], .int(2))
        XCTAssertEqual(value["b"], .double(1))
        XCTAssertNil(value["b"]?.int)
        XCTAssertNil(value["c"]?.int)
        XCTAssertEqual(value["c"]?.bool, true)
        XCTAssertEqual(value["e"]?.string, "😀")
        XCTAssertEqual(value.object?.keys, ["a", "b", "c", "d", "e"])
        XCTAssertEqual(try JSON.parse(" [1, 99999999999999999999] ").array?[1], .double(1e20))
        for bad in ["", "{", "[1,]", "{'a':1}", "01", "NaN", "\"\u{01}\"", "[1] x", String(repeating: "[", count: 600)] {
            XCTAssertThrowsError(try JSON.parse(bad), bad)
        }
        XCTAssertThrowsError(try JSON.parse(Data([0x22, 0xff, 0x22])))
    }

    func testJSONEncodingMatchesPythonEnsureASCII() {
        let value = JSON.dict([("a", .strings(["x", "ž", "😀", "\"\\\n\u{7f}"])), ("b", .int(1)), ("c", .bool(false))])
        XCTAssertEqual(value.compact(), "{\"a\":[\"x\",\"\\u017e\",\"\\ud83d\\ude00\",\"\\\"\\\\\\n\\u007f\"],\"b\":1,\"c\":false}")
        XCTAssertEqual(JSON.array([.string("a"), .int(1)]).spaced(), "[\"a\", 1]")
    }

    func testPythonTextHelpers() throws {
        XCTAssertEqual(try Wire.displayText(.string(" a \t b\u{202e}\u{0}  ")), "a b")
        XCTAssertEqual(try Wire.displayText(.string("\u{1c}x\u{1f}")), "x")
        XCTAssertThrowsError(try Wire.displayText(.int(1)))
        XCTAssertEqual(PyText.baseName("/private/repos/docs/"), "docs")
        XCTAssertEqual(PyText.baseName(""), "")
        XCTAssertEqual(PyText.baseName("a/."), "a")
        XCTAssertTrue(Address.valid("alice/shop/code"))
        XCTAssertTrue(Address.valid("alice/code"))
        XCTAssertTrue(Address.valid("alice/defaults/code"))
        for bad in ["alice/default/code", "Alice/code", "alice", "a/b/c/d", "alice/shop;rm", "alice//code",
                    "a/" + String(repeating: "b", count: 33)] {
            XCTAssertFalse(Address.valid(bad), bad)
        }
        XCTAssertTrue(Address.uuid("123e4567-e89b-12d3-a456-426614174000"))
        XCTAssertFalse(Address.uuid("123E4567-E89B-12D3-A456-426614174000"))
        XCTAssertFalse(Address.uuid("{123e4567-e89b-12d3-a456-426614174000}"))
    }

    func testVersionProbe() {
        func check(_ text: String, _ minimum: AppVersion = AppVersion(1, 7, 0)) -> Bool? {
            Client.versionAtLeast(Data(text.utf8), minimum)
        }
        XCTAssertEqual(check("suprowire 1.7.0\n"), true)
        XCTAssertEqual(check("suprowire 1.6.1"), false)
        XCTAssertEqual(check("suprowire 1.7.0-rc.1"), false)
        XCTAssertEqual(check("suprowire 2.1.0", AppVersion(2, 1, 0)), true)
        // A pre-release is older than its own release only.
        for (version, supported) in [("3.0.0", true), ("3.0.1", true), ("3.1.0-beta.1", true), ("4.0.0-rc.1", true),
                                     ("3.0.0-rc.1", false), ("2.99.99", false), ("2.4.2", false)] {
            XCTAssertEqual(check("suprowire " + version, Client.minimumVersion), supported, version)
        }
        XCTAssertNil(check("suprowire 3.1.0-"))
        XCTAssertNil(check("unexpected"))
        XCTAssertNil(check("suprowire 1.7"))
        XCTAssertNil(check("suprowire 1.7.0 extra"))
        XCTAssertNil(check("suprowire 123456.0.0"))
    }
}
