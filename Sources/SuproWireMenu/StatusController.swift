import AppKit
import Combine
import SuproWireKit
import SwiftUI

/// A panel that takes keyboard focus without activating the app, so the
/// frontmost app keeps its selection for the Selection capture.
final class FloatingPanel: NSPanel {
    var onBack: (() -> Void)?
    var onSend: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 405, height: 300),
                   styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
                   backing: .buffered, defer: true)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { onBack?() }
}

/// The menu bar item and its panel.
@MainActor
final class StatusController: NSObject, NSWindowDelegate {
    let state: AppState
    let updater: Updater?
    let item: NSStatusItem
    let panel = FloatingPanel()
    var openSettings: () -> Void = {}
    private var hosting: NSHostingController<PanelView>?
    private var cancellables: Set<AnyCancellable> = []
    private var lastImageKey = ""

    init(state: AppState, updater: Updater? = nil) {
        self.state = state
        self.updater = updater
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("SuproWire")
        }
        panel.delegate = self
        panel.onBack = { [weak self] in self?.state.back() }
        let controller = NSHostingController(rootView: panelView())
        controller.sizingOptions = [.preferredContentSize]
        // The title bar is hidden. Without this, the preferred size keeps room for it below the content.
        if #available(macOS 13.3, *) { controller.safeAreaRegions = [] }
        hosting = controller
        panel.contentViewController = controller
        state.onSnip = { [weak self] hiding in self?.snip(hiding) }
        state.onClose = { [weak self] in self?.hidePanel() }
        state.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.update() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.update() }
            .store(in: &cancellables)
        controller.publisher(for: \.preferredContentSize)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.position() }
            .store(in: &cancellables)
        update()
    }

    private func panelView() -> PanelView {
        PanelView(state: state, updater: updater, maxHeight: maxHeight(), showMenu: { [weak self] in self?.showMenu($0) })
    }

    // MARK: Clicks

    @objc private func clicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            state.toggle()
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.type == .rightMouseUp || flags.contains(.option) || flags.contains(.control) {
            state.compose()
        } else if flags.contains(.command) {
            // The plugin's middle click: refresh and check the last delivery.
            state.refresh()
            state.checkDelivery()
        } else {
            state.toggle()
        }
    }

    func showMenu(_ anchor: NSView?) {
        let menu = NSMenu()
        let settings = NSMenuItem(title: state.strings.t("menu.settings"), action: #selector(settingsChosen),
                                  keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        if let updater {
            let update: NSMenuItem
            if let version = updater.ready {
                update = NSMenuItem(title: state.strings.t("menu.install", version.description),
                                    action: #selector(installChosen), keyEquivalent: "")
                update.isEnabled = state.free
            } else {
                update = NSMenuItem(title: state.strings.t("menu.update"), action: #selector(updateChosen),
                                    keyEquivalent: "")
            }
            update.target = self
            menu.addItem(update)
            menu.autoenablesItems = false
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: state.strings.t("menu.quit"), action: #selector(quitChosen), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        if let anchor {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
        } else if let button = item.button {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
        }
    }

    @objc private func settingsChosen() {
        state.close()
        openSettings()
    }

    @objc private func updateChosen() { updater?.check(asked: true) }
    @objc private func installChosen() { updater?.installNow() }

    @objc private func quitChosen() { NSApp.terminate(nil) }

    // MARK: Panel

    private func update() {
        let showing = state.opened && !state.snipping
        if showing && !panel.isVisible {
            hosting?.rootView = panelView()
            position()
            panel.orderFrontRegardless()
            panel.makeKey()
        } else if !showing && panel.isVisible {
            panel.orderOut(nil)
        }
        item.button?.highlight(state.opened)
        updateButton()
    }

    private func hidePanel() {
        if panel.isVisible { panel.orderOut(nil) }
        item.button?.highlight(false)
    }

    private func snip(_ hiding: Bool) {
        if hiding { panel.orderOut(nil) } else { update() }
    }

    private func screen() -> NSScreen? {
        item.button?.window?.screen ?? NSScreen.main
    }

    private func maxHeight() -> CGFloat {
        (screen()?.visibleFrame.height ?? 800) - 24
    }

    private func position() {
        guard let button = item.button, let window = button.window, let screen = screen() else { return }
        let size = hosting?.preferredContentSize ?? panel.frame.size
        let height = min(size.height, maxHeight())
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        var x = anchor.midX - size.width / 2
        x = max(visible.minX + 8, min(x, visible.maxX - size.width - 8))
        let y = anchor.minY - 6 - height
        panel.setFrame(NSRect(x: x, y: max(visible.minY, y), width: size.width, height: height), display: true)
    }

    func windowDidResignKey(_ notification: Notification) {
        // Clicking elsewhere closes the panel, as an outside click does in the plugin.
        // A capture or a picker menu keeps it.
        if state.snipping || state.grabRunning { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state.opened, !self.panel.isKeyWindow, !self.state.snipping,
                  !self.state.grabRunning, NSApp.modalWindow == nil else { return }
            if self.panel.attachedSheet != nil || self.panel.childWindows?.isEmpty == false { return }
            self.state.close()
        }
    }

    // MARK: Status item

    private func updateButton() {
        guard let button = item.button else { return }
        let count = state.locked || !Settings.showCount ? 0 : state.attentionCount
        let warning = state.warning
        let text = count > 0 ? state.strings.number(count) : ""
        let key = "\(text)|\(warning)"
        if key != lastImageKey {
            lastImageKey = key
            button.image = StatusImage.make(count: text, warning: warning)
        }
        let tooltip = state.locked ? "SuproWire" : state.tooltip
        if button.toolTip != tooltip { button.toolTip = tooltip }
    }
}

/// The menu bar image: the two speech bubbles in the menu bar's text color,
/// a warning dot, and a mint badge with the number of pending questions.
enum StatusImage {
    @MainActor static let mask: CGImage? = {
        // Keep only the bright bubbles of the app icon, cropped to their box.
        guard let cg = Theme.mark.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let side = cg.width
        let crop = CGRect(x: side * 80 / 512, y: side * 80 / 512, width: side * 352 / 512, height: side * 352 / 512)
        guard let cropped = cg.cropping(to: crop) else { return nil }
        let width = 64, height = 64
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
        var alpha = [UInt8](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            let r = Double(pixels[i * 4]), g = Double(pixels[i * 4 + 1]), b = Double(pixels[i * 4 + 2])
            let a = Double(pixels[i * 4 + 3])
            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            // The background is dark navy, the bubbles bright. Map the edge smoothly.
            let value = max(0, min(1, (luminance - 60) / 80)) * a
            // In an image mask, 0 paints and 255 masks out.
            alpha[i] = 255 - UInt8(max(0, min(255, value)))
        }
        guard let provider = CGDataProvider(data: Data(alpha) as CFData) else { return nil }
        return CGImage(maskWidth: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                       provider: provider, decode: nil, shouldInterpolate: true)
    }()

    @MainActor
    static func make(count: String, warning: Bool) -> NSImage {
        let markSide: CGFloat = 18
        let font = NSFont.systemFont(ofSize: 10, weight: .bold)
        let textSize = (count as NSString).size(withAttributes: [.font: font])
        let badgeHeight: CGFloat = 15
        let badgeWidth = count.isEmpty ? 0 : max(badgeHeight, ceil(textSize.width) + 8)
        let width = markSide + (count.isEmpty ? 0 : 4 + badgeWidth)
        let height: CGFloat = 22
        let mask = self.mask
        let plain = count.isEmpty && !warning
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let markRect = CGRect(x: 0, y: (height - markSide) / 2, width: markSide, height: markSide)
            if let mask {
                context.saveGState()
                context.clip(to: markRect, mask: mask)
                (plain ? NSColor.black : NSColor.labelColor).setFill()
                context.fill(markRect)
                context.restoreGState()
            }
            if warning {
                let dot = CGRect(x: markRect.maxX - 7, y: markRect.minY, width: 7, height: 7)
                NSColor.systemOrange.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            if !count.isEmpty {
                let rect = CGRect(x: markSide + 4, y: (height - badgeHeight) / 2, width: badgeWidth, height: badgeHeight)
                Theme.wireMintNS.setFill()
                NSBezierPath(roundedRect: rect, xRadius: badgeHeight / 2, yRadius: badgeHeight / 2).fill()
                let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Theme.badgeTextNS]
                (count as NSString).draw(at: NSPoint(x: rect.midX - textSize.width / 2,
                                                     y: rect.midY - textSize.height / 2), withAttributes: attributes)
            }
            return true
        }
        // A plain mark follows the menu bar like other menu extras.
        image.isTemplate = plain
        image.accessibilityDescription = "SuproWire"
        return image
    }
}
