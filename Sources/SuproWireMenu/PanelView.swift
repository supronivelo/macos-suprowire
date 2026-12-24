import AppKit
import SuproWireKit
import SwiftUI

/// The panel content. A port of the layout in `BarWidget.qml`. All CLI text is
/// shown with `Text(verbatim:)`, so it is never read as Markdown or a link.
struct PanelView: View {
    @ObservedObject var state: AppState
    var updater: Updater? = nil
    var maxHeight: CGFloat = 640
    var showMenu: (NSView?) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Header(state: state, showMenu: showMenu)
            if let updater { AppUpdateRow(state: state, updater: updater) }
            if state.overview && state.outdated {
                UpdateView(state: state)
            } else {
                content
            }
        }
        .padding(14)
        .frame(width: 405, alignment: .topLeading)
        .background(KeyCatcher(state: state))
        // The panel hides its title bar. Do not reserve room for it.
        .ignoresSafeArea()
    }

    private var content: some View {
        Group {
            if state.overview && state.showingAttention && state.query.isEmpty && state.hasAttentionContent {
                AttentionView(state: state)
            }
            if state.overview, let notice = notice {
                Text(verbatim: notice)
                    .foregroundStyle(state.problem.isEmpty ? Theme.muted : Theme.urgent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if state.overview && !state.receipt.isEmpty {
                ReceiptRow(state: state)
            }
            if state.overview {
                DirectoryView(state: state, listHeight: listHeight)
            }
            if !state.pairing.isEmpty {
                PairingView(state: state)
            }
            if state.composing {
                ComposerView(state: state)
            }
        }
    }

    private var listHeight: CGFloat {
        // Leave room for the header, attention cards and notices, as the plugin does.
        var used: CGFloat = 90
        if state.hasAttentionContent && state.query.isEmpty { used += 250 }
        if !state.receipt.isEmpty { used += 30 }
        if updater?.notice != nil { used += 80 }
        return min(570, max(100, maxHeight - used))
    }

    private var notice: String? {
        if !state.loaded { return nil }
        let t = state.strings
        if !state.problem.isEmpty { return t.t("error." + state.problem, fallback: t.t("error.failed")) }
        var notices: [String] = []
        if state.unavailable { notices.append(t.t("partial")) }
        if !state.hiddenNamespaces.isEmpty { notices.append(t.t("ambiguous", state.hiddenNamespaces)) }
        if notices.isEmpty && state.agents.isEmpty { notices.append(t.t("pair")) }
        return notices.isEmpty ? nil : notices.joined(separator: "\n")
    }
}

/// Catches Esc and ⌘↩ when no text field has focus.
private struct KeyCatcher: View {
    @ObservedObject var state: AppState
    var body: some View {
        ZStack {
            Button("") { state.back() }.keyboardShortcut(.cancelAction)
            Button("") { state.send() }.keyboardShortcut(.return, modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}

struct ActionButton: View {
    let title: String
    var icon: String? = nil
    var color: Color = Theme.ink
    var help: String? = nil
    var bordered = false
    var selected = false
    var leading = false
    var highlighted = false
    let action: () -> Void
    @SwiftUI.Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon { Text(verbatim: icon).fontWeight(.semibold) }
                Text(verbatim: title).lineLimit(1)
                if leading { Spacer(minLength: 0) }
            }
            .foregroundStyle(color)
            .padding(.horizontal, bordered || selected || leading ? 10 : 4)
            .padding(.vertical, bordered || selected || leading ? 6 : 2)
            .frame(maxWidth: bordered || selected || leading ? .infinity : nil,
                   alignment: leading ? .leading : .center)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? color.opacity(0.14) : (hovering || highlighted) ? Theme.hover : .clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(bordered ? Color.primary.opacity(0.28) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.48)
        .onHover { hovering = $0 }
        .help(help ?? "")
        .accessibilityLabel(help ?? title)
    }
}

private struct Header: View {
    @ObservedObject var state: AppState
    let showMenu: (NSView?) -> Void
    @State private var anchor: NSView?

    var body: some View {
        let t = state.strings
        HStack(spacing: 6) {
            if !state.overview {
                ActionButton(title: "←", help: t.t(state.pairing.isEmpty ? "back" : "return")) { state.back() }
                    .disabled(state.busy)
            }
            Image(nsImage: Theme.mark)
                .resizable()
                .interpolation(.high)
                .frame(width: 32, height: 32)
                .padding(.trailing, 3)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "SuproWire").font(.headline)
                if !state.overview {
                    Text(verbatim: t.t(state.pairing.isEmpty ? "sendTo" : "connect"))
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                } else if state.loaded && state.problem.isEmpty {
                    Text(verbatim: t.t("count.visible")).font(.caption).foregroundStyle(Theme.muted)
                }
            }
            Spacer(minLength: 0)
            if state.overview && state.loaded && state.problem.isEmpty {
                Text(verbatim: t.t("count.online", state.ratio))
                    .foregroundStyle(Theme.muted)
                    .help(t.t("count.help"))
                    .accessibilityHint(Text(verbatim: t.t("count.help")))
            }
            ActionButton(title: "⋯", help: t.t("menu.settings")) { showMenu(anchor) }
                .background(AnchorView(view: $anchor))
            ActionButton(title: "×", help: t.t("close")) { state.close() }
        }
    }
}

/// Exposes an AppKit view so a menu can pop up under a SwiftUI button.
private struct AnchorView: NSViewRepresentable {
    @SwiftUI.Binding var view: NSView?
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { self.view = view }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private struct ReceiptRow: View {
    @ObservedObject var state: AppState

    var body: some View {
        let t = state.strings
        let text = state.receiptError ? state.lastTarget + " · " + t.t(state.receipt)
            : t.t("receipt." + state.receipt, state.lastTarget)
        let color = state.receiptWarning ? Theme.warning
            : state.receipt == "read" || state.receipt == "replied" ? Theme.wireMint : Theme.wireBlue
        HStack(alignment: .top) {
            Text(verbatim: text)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            ActionButton(title: "×", help: t.t("dismiss")) { state.dismissReceipt() }
        }
    }
}

// MARK: Update

/// A new version of this app, or why it was not installed.
private struct AppUpdateRow: View {
    @ObservedObject var state: AppState
    @ObservedObject var updater: Updater

    var body: some View {
        let t = state.strings
        if let notice = updater.notice {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    Text(verbatim: t.t(notice.key, notice.version?.description ?? ""))
                        .foregroundStyle(notice.warning ? Theme.warning : Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if notice.dismissible {
                        ActionButton(title: "×", help: t.t("update.dismiss")) { updater.dismiss() }
                    }
                }
                switch notice.action {
                case .none:
                    EmptyView()
                case .check:
                    ActionButton(title: t.t("update.check"), bordered: true) { updater.check(asked: true) }
                case .install:
                    ActionButton(title: t.t("update.install"), bordered: true) { updater.installNow() }
                        .disabled(!state.free)
                case .download(let page):
                    ActionButton(title: t.t("update.download"), icon: "↗", bordered: true) {
                        NSWorkspace.shared.open(page)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.wireBlue.opacity(0.09)))
        }
    }
}

/// All that the panel shows with an older client.
private struct UpdateView: View {
    @ObservedObject var state: AppState

    var body: some View {
        let t = state.strings
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: t.t("error.update_required")).fontWeight(.bold).foregroundStyle(Theme.warning)
            Text(verbatim: t.t("updateHint")).fixedSize(horizontal: false, vertical: true)
            ActionButton(title: t.t(state.loading ? "loading" : "updateCheck"), bordered: true) { state.refresh() }
                .disabled(state.loading)
        }
    }
}

// MARK: Questions

private struct AttentionView: View {
    @ObservedObject var state: AppState
    /// The height of the cards, so the list is only as tall as its content.
    @State private var cardsHeight: CGFloat = 0

    var body: some View {
        let t = state.strings
        VStack(alignment: .leading, spacing: 6) {
            if !state.questions.isEmpty {
                Text(verbatim: state.attentionTitle).fontWeight(.bold).foregroundStyle(Theme.wireBlue)
            }
            if state.attentionUnavailable || state.openFailed {
                Text(verbatim: t.t(state.attentionUnavailable ? "error.questions" : "error.openChat"))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !state.questions.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(state.questions, id: \.id) { question in
                                QuestionCard(state: state, question: question).id(question.id)
                            }
                        }
                        .background(GeometryReader { proxy in
                            Color.clear.preference(key: CardsHeight.self, value: proxy.size.height)
                        })
                    }
                    .frame(height: min(230, cardsHeight))
                    .onPreferenceChange(CardsHeight.self) { cardsHeight = $0 }
                    .onChange(of: state.manualId) { id in
                        if !id.isEmpty { withAnimation { proxy.scrollTo(id) } }
                    }
                }
            }
        }
    }
}

private struct RowsHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct CardsHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct QuestionCard: View {
    @ObservedObject var state: AppState
    let question: Question

    var body: some View {
        let t = state.strings
        let clientName = Model.clientName(question.client)
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: question.agent)
                    .font(.caption).fontWeight(.bold)
                    .foregroundStyle(Theme.wireBlue)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(verbatim: created)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
            }
            Text(verbatim: question.question)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(verbatim: clientName + (question.project.isEmpty ? "" : " · " + question.project))
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                Spacer(minLength: 4)
                ActionButton(title: t.t("openChat"), icon: "↗", color: Theme.wireMint) { state.openChat(question.id) }
                    .disabled(state.openRunning)
            }
            if state.manualId == question.id {
                Text(verbatim: t.t("manualChat", clientName))
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.wireBlue.opacity(0.09)))
    }

    private var created: String {
        let date = Date(timeIntervalSince1970: Double(question.createdAt) / 1000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: state.strings.language)
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

// MARK: Directory

private struct DirectoryView: View {
    @ObservedObject var state: AppState
    let listHeight: CGFloat
    /// The measured height of the rows. Rows inside the visible height are
    /// all laid out, so a short list ends with its last row.
    @State private var rowsHeight: CGFloat = 0

    var body: some View {
        let t = state.strings
        let query = state.query.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                SearchField(state: state,
                            placeholder: t.t(state.loading && state.choices.isEmpty ? "loading" : "searchAgents"))
                    .frame(height: 22)
                if !state.query.isEmpty {
                    ActionButton(title: "×", help: t.t("clear")) {
                        state.query = ""
                        state.focusSearch()
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.2)))

            if !query.isEmpty && state.listing.isEmpty && !state.loading {
                Text(verbatim: t.t("noMatches")).foregroundStyle(Theme.muted).frame(maxWidth: .infinity)
                let address = query.lowercased()
                if Address.valid(address), address.split(separator: "/").count == 3 {
                    if let group = state.book.groups.first(where: { $0.ns == Address.namespace(address) && $0.needsSharedChat }) {
                        ListingCell(state: state, item: .connect(ns: group.ns), highlighted: false, filtering: true)
                    }
                } else if state.book.groups.contains(where: { $0.needsSharedChat }) {
                    Text(verbatim: t.t("team.searchHint"))
                        .font(.caption).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !state.listing.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(state.listing.enumerated()), id: \.offset) { index, item in
                                ListingCell(state: state, item: item, highlighted: state.currentIndex == index,
                                            filtering: !query.isEmpty)
                                    .id(index)
                            }
                        }
                        .background(GeometryReader { proxy in
                            Color.clear.preference(key: RowsHeight.self, value: proxy.size.height)
                        })
                    }
                    .frame(height: min(listHeight, rowsHeight > 0 ? min(rowsHeight, estimatedHeight) : estimatedHeight))
                    .onPreferenceChange(RowsHeight.self) { rowsHeight = $0 }
                    .onChange(of: state.currentIndex) { index in
                        if let index { proxy.scrollTo(index) }
                    }
                    .onChange(of: state.scrollSerial) { _ in proxy.scrollTo(0, anchor: .top) }
                }
            }
        }
    }

    private var estimatedHeight: CGFloat {
        state.listing.reduce(0) { total, item in
            switch item {
            case .namespace: return total + 35
            case .section: return total + 31
            case .connect: return total + 46
            case .person(let entry):
                let row = Model.withActivity(entry.row, state.activityByPin, state.remoteUntil, state.activityClock)
                let step = Model.listedStep(row)
                let base = total + 29 + (Model.computer(row).isEmpty ? 0 : 15)
                if !step.isEmpty { return base + 4 + 14 * CGFloat(min(3, step.count / 45 + 1)) }
                return base + (Model.showsActivity(row) && !Model.activityReason(row).isEmpty ? 17 : 0)
            }
        }
    }
}

private struct ListingCell: View {
    @ObservedObject var state: AppState
    let item: ListingItem
    let highlighted: Bool
    let filtering: Bool

    var body: some View {
        switch item {
        case .namespace(let ns, let online, let total, let collapsed):
            HeadingRow(state: state, item: item, section: "", label: ns.uppercased(),
                       count: state.workspaceCount(ns, online, total), collapsed: collapsed, filtering: filtering)
        case .section(let section, _, _, _, let collapsed):
            HeadingRow(state: state, item: item, section: section, label: state.labels[section] ?? section,
                       count: nil, collapsed: collapsed, filtering: filtering)
        case .connect(let ns):
            HStack(spacing: 8) {
                Text(verbatim: state.strings.t("team.needsChat", ns))
                    .font(.caption).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                ActionButton(title: state.strings.t("team.how"), color: Theme.wireBlue,
                             help: state.strings.t("setupIntro", ns), highlighted: highlighted) {
                    state.showPairing(ns)
                }
                .fixedSize()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        case .person(let entry):
            AgentRowView(state: state, entry: entry, highlighted: highlighted)
        }
    }
}

private struct HeadingRow: View {
    @ObservedObject var state: AppState
    let item: ListingItem
    let section: String
    let label: String
    let count: String?
    let collapsed: Bool
    let filtering: Bool
    @State private var hovering = false

    var body: some View {
        let arrow = collapsed ? "▸" : "▾"
        HStack(spacing: 9) {
            if section.isEmpty {
                Text(verbatim: arrow).foregroundStyle(Theme.wireBlue).opacity(filtering ? 0 : 1)
            } else {
                StrokeIcon(path: Icons.group(section), color: Theme.wireBlue, width: 1.85, size: 18)
            }
            Text(verbatim: label)
                .font(.caption).fontWeight(.bold)
                .foregroundStyle(section.isEmpty ? Theme.wireBlue : Theme.muted)
                .lineLimit(1)
            if section.isEmpty {
                Rectangle().fill(Color.primary.opacity(0.17)).frame(height: 1)
            } else {
                Spacer(minLength: 0)
            }
            if let count {
                Text(verbatim: count).font(.caption).foregroundStyle(Theme.muted)
                    .fixedSize()
                    .help(state.strings.t("count.help"))
            }
            if !section.isEmpty && !filtering {
                Text(verbatim: arrow).font(.caption).foregroundStyle(Theme.muted)
            }
        }
        .padding(.leading, section.isEmpty ? 5 : 15)
        .padding(.trailing, 9)
        .frame(height: section.isEmpty ? 35 : 31)
        .background(RoundedRectangle(cornerRadius: 6).fill(!filtering && hovering ? Theme.hover : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { state.fold(item) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [label, count].compactMap { $0 }.joined(separator: ", ")))
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(Text(verbatim: collapsed ? "collapsed" : "expanded"))
        .accessibilityAction { state.fold(item) }
    }
}

struct AgentRowView: View {
    @ObservedObject var state: AppState
    let entry: Entry
    let highlighted: Bool
    @State private var hovering = false

    var body: some View {
        let t = state.strings
        let row = Model.withActivity(entry.row, state.activityByPin, state.remoteUntil, state.activityClock)
        let canPick = !entry.sources.isEmpty
        let connection = Model.status(row)
        let diagnostic = Model.statusDetail(row)
        let activity = Model.activity(row)
        let reason = Model.activityReason(row)
        let listedStep = Model.listedStep(row)
        let computer = Model.computer(row)
        let reported = Model.showsActivity(row)
        let activityLabel = activity.isEmpty ? "" : t.t(Model.activityKey(row))
        let reasonLabel = reason.isEmpty ? "" : t.t("reason." + reason)
        let activityDetail = [activityLabel, activity == "sleeping" ? t.t("activity.sleepingHint") : reasonLabel]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let stateColor = connection == "needs_action" ? Theme.urgent
            : Model.closed(row) ? Theme.warning
            : Model.connected(row) ? Theme.wireMint : Theme.muted

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                StateIcon(client: row.client, color: stateColor, offline: connection == "offline")
                    .frame(width: 18)
                Text(verbatim: entry.agent)
                    .fontWeight(canPick ? .bold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if reported {
                    ActivityBadge(activity: activity, label: activityLabel)
                        .frame(maxWidth: 170, alignment: .trailing)
                } else {
                    Text(verbatim: t.t(Model.statusLabel(row)))
                        .font(.caption)
                        .foregroundStyle(connection == "needs_action" ? stateColor : Theme.muted)
                        .lineLimit(1)
                        .frame(maxWidth: 170, alignment: .trailing)
                }
                Text(verbatim: canPick ? "›" : " ")
                    .font(.title3)
                    .foregroundStyle(Theme.wireBlue)
                    .frame(width: 10)
            }
            .frame(minHeight: 29)
            if !computer.isEmpty {
                Text(verbatim: computer)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 27)
                    .padding(.top, -5)
                    .padding(.bottom, 5)
            }
            if reported && !reasonLabel.isEmpty {
                Text(verbatim: reasonLabel)
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.87))
                    .padding(.leading, 27)
                    .padding(.top, -3)
                    .padding(.bottom, 4)
            }
            if !listedStep.isEmpty {
                Text(verbatim: listedStep)
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.87))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 27)
                    .padding(.top, -3)
                    .padding(.bottom, 4)
            }
        }
        .padding(.leading, 15)
        .padding(.trailing, 9)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(canPick && (hovering || highlighted) ? Theme.hover : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if canPick { state.begin(entry.agent) } }
        .help(state.loading ? "" : Self.tooltip(entry, row, diagnostic, activityDetail, t))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [entry.agent, Model.clientName(row.client), computer,
                                            t.t(Model.statusLabel(row)), activityDetail,
                                            diagnostic.isEmpty ? "" : t.t("state." + diagnostic), Model.nextStep(row)]
            .filter { !$0.isEmpty }.joined(separator: " · ")))
        .accessibilityAddTraits(canPick ? .isButton : .isStaticText)
        .accessibilityAction { if canPick { state.begin(entry.agent) } }
    }

    /// In the order of the plugin.
    static func tooltip(_ entry: Entry, _ row: AgentRow, _ diagnostic: String, _ activityDetail: String,
                        _ t: Strings) -> String {
        let detail = Model.detail(row), visibility = Model.visibility(row), advice = Model.nextStep(row)
        var text = entry.agent + "\n"
            + t.t(entry.kind == "other" && Model.connected(row) ? "agent.elsewhere" : "agent." + entry.kind)
            + " · " + t.t(Model.statusLabel(row))
        if !activityDetail.isEmpty { text += "\n" + activityDetail }
        if row.remote { text += "\n" + t.t("otherWorkspace") }
        if !visibility.isEmpty { text += "\n" + t.t("visibility." + visibility) }
        if !detail.isEmpty { text += "\n" + detail }
        if !diagnostic.isEmpty { text += "\n" + t.t("state." + diagnostic) }
        if !advice.isEmpty { text += "\n" + advice }
        if row.creationType == "generated" { text += "\n" + t.t("generatedName") }
        if entry.sources.isEmpty { text += "\n" + t.t("noRoute") }
        return text
    }
}

/// The icon of the client in the color of the state. An unknown client keeps a dot.
private struct StateIcon: View {
    let client: String?
    let color: Color
    let offline: Bool

    var body: some View {
        if let image = Icons.clients[Model.clientIcon(client)] {
            Image(nsImage: image)
                .resizable()
                .renderingMode(.template)
                .foregroundStyle(color)
                .opacity(offline ? 0.6 : 1)
                .frame(width: 15, height: 15)
        } else {
            Circle()
                .fill(offline ? Color.clear : color)
                .overlay(Circle().strokeBorder(offline ? color : .clear, lineWidth: 1))
                .frame(width: 8, height: 8)
        }
    }
}

private struct ActivityBadge: View {
    let activity: String
    let label: String

    var body: some View {
        let ink = Theme.activity(activity)
        HStack(spacing: 5) {
            StrokeIcon(path: Icons.activity(activity), color: ink)
            Text(verbatim: label).font(.caption).fontWeight(.bold).foregroundStyle(ink).lineLimit(1)
        }
        .padding(.leading, 6)
        .padding(.trailing, 7)
        .frame(minHeight: 20)
        .background(RoundedRectangle(cornerRadius: 5).fill(ink.opacity(0.11)))
    }
}

// MARK: Pairing

private struct PairingView: View {
    @ObservedObject var state: AppState
    @State private var copied = false

    var body: some View {
        let t = state.strings
        let command = "suprowire connect --workspace " + state.pairing
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: t.t("setupIntro", state.pairing)).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: t.t("setupSteps")).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: command)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.2)))
            ActionButton(title: t.t(copied ? "copied" : "copyCommand"), color: Theme.wireBlue, selected: true) {
                // The app only copies the command. The agent's own CLI pairs.
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                copied = true
            }
            .keyboardShortcut(.defaultAction)
            ActionButton(title: t.t("checkAgain"), bordered: true) { state.back() }
        }
        .onChange(of: state.pairing) { _ in copied = false }
    }
}

// MARK: Composer

private struct ComposerView: View {
    @ObservedObject var state: AppState

    var body: some View {
        let t = state.strings
        VStack(alignment: .leading, spacing: 10) {
            LabeledPicker(label: t.t("to")) {
                PickerButton(state: state, options: state.choices, value: state.recipient, prompt: t.t("pick"),
                             opens: nil) { state.begin($0) }
            }
            LabeledPicker(label: t.t("from")) {
                PickerButton(state: state, options: state.sources, value: state.sender, prompt: t.t("pickSender"),
                             opens: .fromPicker) { state.chooseSender($0) }
            }
            if !state.waitingKey.isEmpty {
                Text(verbatim: t.t(state.waitingKey)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 5) {
                ForEach(["selection", "clipboard", "region"], id: \.self) { kind in
                    ActionButton(title: t.t(kind), bordered: true) { state.capture(kind) }
                }
            }
            .disabled(state.busy)
            if !state.token.isEmpty {
                HStack {
                    CapturePreview(state: state, token: state.token)
                        .frame(height: 90)
                        .frame(maxWidth: .infinity)
                    ActionButton(title: "×", help: t.t("remove")) { state.dropImage() }
                        .disabled(state.busy)
                }
            }
            MessageEditor(state: state, placeholder: t.t("placeholder"))
                .frame(height: 124)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.28)))
            if !state.sender.isEmpty {
                Text(verbatim: t.t("reply", state.sender))
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(verbatim: error).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            }
            ActionButton(title: t.t(state.busy ? "working" : "send"), color: Theme.accent, selected: true) { state.send() }
                .disabled(!state.canSend)
        }
    }

    private var error: String? {
        let t = state.strings
        if state.message.utf16.count > 16000 { return t.t("error.too_large") }
        if !state.errorCode.isEmpty { return t.t("error." + state.errorCode, fallback: t.t("error.failed")) }
        return nil
    }
}

private struct LabeledPicker<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: label).font(.caption).foregroundStyle(Theme.muted)
            content().frame(maxWidth: .infinity)
        }
    }
}

/// The region preview. The image is read through the private capture store,
/// which checks the file before it is shown.
private struct CapturePreview: View {
    @ObservedObject var state: AppState
    let token: String
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                Color.clear
            }
        }
        .task(id: token) {
            let captures = state.captures
            let current = token
            let data: Data? = await Task.detached {
                guard let path = try? captures.screenshotPath(current) else { return nil }
                return FileManager.default.contents(atPath: path)
            }.value
            if current == token { image = data.flatMap(NSImage.init(data:)) }
        }
    }
}
