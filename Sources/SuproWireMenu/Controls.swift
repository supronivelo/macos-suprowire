import AppKit
import SwiftUI

/// The recipient search. ↑/↓ move the highlight, Return picks it, and Esc
/// clears the text or closes the panel.
struct SearchField: NSViewRepresentable {
    @ObservedObject var state: AppState
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(state) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.state = state
        field.placeholderString = placeholder
        if field.stringValue != state.query { field.stringValue = state.query }
        let focus = state.focus
        if focus.target == .search && context.coordinator.serial != focus.serial {
            context.coordinator.serial = focus.serial
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                window.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var state: AppState
        var serial = -1

        init(_ state: AppState) { self.state = state }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            var text = field.stringValue
            if text.count > 128 {
                text = String(text.prefix(128))
                field.stringValue = text
            }
            state.query = text
            state.scrollSerial += 1
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                state.move(-1)
            case #selector(NSResponder.moveDown(_:)):
                state.move(1)
            case #selector(NSResponder.insertNewline(_:)):
                state.pick()
            case #selector(NSResponder.cancelOperation(_:)):
                if state.query.isEmpty { state.close() } else { state.query = "" }
            default:
                return false
            }
            return true
        }
    }
}

/// The plain-text message editor. ⌘↩ sends, Esc discards the draft and Tab
/// moves focus instead of inserting a tab.
struct MessageEditor: NSViewRepresentable {
    @ObservedObject var state: AppState
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(state) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let text = EditorView()
        text.coordinator = context.coordinator
        text.delegate = context.coordinator
        text.isRichText = false
        text.importsGraphics = false
        text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        text.textColor = .labelColor
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 6, height: 8)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.setAccessibilityLabel(placeholder)
        scroll.documentView = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? EditorView else { return }
        context.coordinator.state = state
        text.placeholder = placeholder
        text.isEditable = !state.busy
        if text.string != state.message {
            text.string = state.message
            text.setSelectedRange(NSRange(location: (text.string as NSString).length, length: 0))
            text.scrollToEndOfDocument(nil)
        }
        let focus = state.focus
        if focus.target == .editor && context.coordinator.serial != focus.serial {
            context.coordinator.serial = focus.serial
            DispatchQueue.main.async { text.window?.makeFirstResponder(text) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var state: AppState
        var serial = -1

        init(_ state: AppState) { self.state = state }

        func textDidChange(_ notification: Notification) {
            guard let text = notification.object as? NSTextView else { return }
            state.message = text.string
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertTab(_:)):
                textView.window?.selectNextKeyView(nil)
            case #selector(NSResponder.insertBacktab(_:)):
                textView.window?.selectPreviousKeyView(nil)
            case #selector(NSResponder.cancelOperation(_:)):
                state.back()
            default:
                return false
            }
            return true
        }
    }

    final class EditorView: NSTextView {
        weak var coordinator: Coordinator?
        var placeholder = "" { didSet { needsDisplay = true } }

        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if (event.keyCode == 36 || event.keyCode == 76) && flags.contains(.command) {
                MainActor.assumeIsolated { coordinator?.state.send() }
                return
            }
            super.keyDown(with: event)
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard string.isEmpty, !placeholder.isEmpty else { return }
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.placeholderTextColor,
                .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            ]
            let origin = NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0),
                                 y: textContainerInset.height)
            (placeholder as NSString).draw(at: origin, withAttributes: attributes)
        }

        override func becomeFirstResponder() -> Bool {
            needsDisplay = true
            return super.becomeFirstResponder()
        }
    }
}

/// A native pop-up for the To and From pickers. The From picker opens itself
/// when the composer needs a sender, as the plugin's dropdown does.
struct PickerButton: NSViewRepresentable {
    @ObservedObject var state: AppState
    let options: [String]
    let value: String
    let prompt: String
    let opens: FocusTarget?
    let onChange: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onChange) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.target = context.coordinator
        button.action = #selector(Coordinator.changed(_:))
        button.lineBreakMode = .byTruncatingMiddle
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.onChange = onChange
        let titles = (value.isEmpty ? [prompt] : []) + options
        if button.itemTitles != titles || context.coordinator.hasPrompt != value.isEmpty {
            button.removeAllItems()
            // addItems(withTitles:) drops duplicates. Agent addresses are unique.
            for title in titles {
                button.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
            }
            if value.isEmpty { button.item(at: 0)?.isEnabled = false }
            context.coordinator.hasPrompt = value.isEmpty
        }
        if let index = titles.firstIndex(of: value.isEmpty ? prompt : value) { button.selectItem(at: index) }
        button.isEnabled = !state.busy && !options.isEmpty
        let focus = state.focus
        if let opens, focus.target == opens && context.coordinator.serial != focus.serial {
            context.coordinator.serial = focus.serial
            DispatchQueue.main.async {
                guard let window = button.window, window.isVisible, button.isEnabled else { return }
                window.makeFirstResponder(button)
                button.performClick(nil)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var onChange: (String) -> Void
        var serial = -1
        var hasPrompt = false

        init(_ onChange: @escaping (String) -> Void) { self.onChange = onChange }

        @objc func changed(_ sender: NSPopUpButton) {
            guard let title = sender.selectedItem?.title, !(hasPrompt && sender.indexOfSelectedItem == 0) else { return }
            onChange(title)
        }
    }
}
