import AppKit
import ApplicationServices
import Foundation
import ImageIO
import SuproWireKit
import UniformTypeIdentifiers

/// Captures that run only on an explicit user request. There is no clipboard
/// monitor or background reader.
enum Capture {
    enum Output: Sendable {
        case text(String)
        case image(String)
    }

    typealias Done = @Sendable (Result<Output, CaptureError>) -> Void

    @MainActor
    static func clipboard() -> Result<Output, CaptureError> {
        Result { .text(try CaptureStore.checkText(NSPasteboard.general.string(forType: .string))) }
            .mapError { $0 as? CaptureError ?? CaptureError("no_text") }
    }

    @MainActor private static var prompted = false
    @MainActor private static var promptedScreen = false

    /// The selected text of the focused element in the frontmost app. The panel
    /// does not activate this app, so the other app keeps its selection.
    @MainActor
    static func selection(_ done: @escaping Done) {
        guard AXIsProcessTrusted() else {
            // Offer the system prompt once per launch, then explain in the panel.
            if !prompted {
                prompted = true
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            done(.failure(CaptureError("accessibility")))
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            done(.failure(CaptureError("no_text")))
            return
        }
        let pid = app.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            let element = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(element, 3)
            var focused: CFTypeRef?
            var selected: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
                done(.failure(CaptureError("no_text")))
                return
            }
            let target = focused as! AXUIElement
            AXUIElementSetMessagingTimeout(target, 3)
            let status = AXUIElementCopyAttributeValue(target, kAXSelectedTextAttribute as CFString, &selected)
            if status == .cannotComplete {
                done(.failure(CaptureError("timeout")))
                return
            }
            let text = status == .success ? selected as? String : nil
            done(Result { .text(try CaptureStore.checkText(text)) }.mapError { $0 as? CaptureError ?? CaptureError("no_text") })
        }
    }

    /// An interactive region capture into a private folder. Cancelling shows nothing.
    @MainActor
    static func region(_ store: CaptureStore, _ done: @escaping Done) {
        // Without Screen Recording, macOS returns only the desktop background.
        guard CGPreflightScreenCaptureAccess() else {
            if !promptedScreen {
                promptedScreen = true
                CGRequestScreenCaptureAccess()
            }
            done(.failure(CaptureError("capture_failed")))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let reserved: (token: String, directory: String)
            do {
                reserved = try store.reserve()
            } catch {
                done(.failure(error as? CaptureError ?? CaptureError("capture_failed")))
                return
            }
            let raw = reserved.directory + "/capture.png"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-i", "-x", "-t", "png", raw]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                store.discard(reserved.token)
                done(.failure(CaptureError("missing_tool")))
                return
            }
            let deadline = Date().addingTimeInterval(120)
            while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if process.isRunning {
                process.terminate()
                store.discard(reserved.token)
                done(.failure(CaptureError("timeout")))
                return
            }
            var info = stat()
            guard lstat(raw, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
                // Esc or a click outside the selection.
                store.discard(reserved.token)
                done(.failure(CaptureError("cancelled")))
                return
            }
            guard info.st_size <= 256 * 1024 * 1024,
                  var data = FileManager.default.contents(atPath: raw) else {
                store.discard(reserved.token)
                done(.failure(CaptureError("too_large")))
                return
            }
            unlink(raw)
            if data.count > CaptureStore.maxPNG {
                // Retina regions are often larger than the attachment limit.
                guard let smaller = downscale(data) else {
                    store.discard(reserved.token)
                    done(.failure(CaptureError("too_large")))
                    return
                }
                data = smaller
            }
            do {
                try store.store(data, token: reserved.token)
                done(.success(.image(reserved.token)))
            } catch {
                done(.failure(error as? CaptureError ?? CaptureError("capture_failed")))
            }
        }
    }

    /// Re-encode a PNG at decreasing sizes until it fits in 4 MiB.
    static func downscale(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        var side = Double(max(width, height))
        for _ in 0..<8 {
            side *= 0.7
            if side < 64 { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(side),
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            if output.length <= CaptureStore.maxPNG { return output as Data }
        }
        return nil
    }
}
