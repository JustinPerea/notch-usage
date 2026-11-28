import SwiftUI
import ServiceManagement

/// Each provider's installed app icon, looked up once by bundle id and cached.
@MainActor
final class IconCache {
    static let shared = IconCache()
    private var cache: [String: NSImage?] = [:]

    func icon(forKind kind: String) -> NSImage? {
        if let hit = cache[kind] { return hit }
        let img = providerBundleIDs[kind]
            .flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? fileIcon(kind)
        img?.size = NSSize(width: 16, height: 16)
        cache[kind] = img
        return img
    }

    /// Providers with no Mac app (Krea) cache an icon fetched at sign-in.
    private func fileIcon(_ kind: String) -> NSImage? {
        let url = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NotchUsage/icons/\(kind).png")
        return NSImage(contentsOf: url)
    }

    /// Drop a cached icon (after a fresh sign-in fetch, e.g.).
    func reset(_ kind: String) { cache.removeValue(forKey: kind) }
}

struct ProviderIcon: View {
    let kind: String

    var body: some View {
        Group {
            if let img = IconCache.shared.icon(forKind: kind) {
                Image(nsImage: img)
                    .interpolation(.high)
                    .resizable()
                    .frame(width: 16, height: 16)
            } else {
                ZStack {
                    Circle().fill(.white.opacity(0.15))
                    Text(kind.prefix(1).uppercased())
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .frame(width: 16, height: 16)
    }
}

enum PanelPage { case main, settings }

final class PanelState: ObservableObject {
    @Published var expanded = false
    @Published var hovered = false
    @Published var page: PanelPage = .main
    /// The black shape's frame in the window's coordinate space (top-left origin),
    /// from a GeometryReader — the truth about where the shape actually is.
    @Published var shapeFrame: CGRect = .zero
    @Published var measuredContentHeight: CGFloat = 240
    @Published var settingsHeight: CGFloat = 360
    /// The back-button frame in window coords, for --selftest-back.
    @Published var backButtonFrame: CGRect = .zero
    var notchSize: CGSize = .zero
    var maxPanelHeight: CGFloat = .infinity
    var rowsNatural: CGFloat = 0
}

private struct ShapeFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

struct BackButtonFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}


private func leftColor(_ left: Double) -> Color {
    if left < 15 { return .red }
    if left <= 40 { return .orange }
    return .white.opacity(0.85)
}

private func relativeReset(_ date: Date?) -> String {
    guard let date else { return "" }
    let s = date.timeIntervalSince(nowProvider())
    if s <= 0 { return "reset" }
    let d = Int(s / 86400), h = Int(s.truncatingRemainder(dividingBy: 86400) / 3600)
    let m = Int(s.truncatingRemainder(dividingBy: 3600) / 60)
    if d > 0 { return "resets in \(d)d \(h)h" }
    if h > 0 { return "resets in \(h)h \(m)m" }
    return "resets in \(m)m"
}

/// Track + fill + pace tick, shared by the mini bars and the detail lines.
/// The tick sits where "on pace" puts the fill's tip; fill shorter than the
/// tick means the window is burning faster than it elapses (amber + "fast").
struct UsageBar: View {
    let left: Double
    var pace: Double? = nil
    var ahead: Bool = false
    var dimmed = false

    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(.white.opacity(0.12))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(dimmed ? .white.opacity(0.3)
                                     : (ahead ? Color.orange : leftColor(left)))
                        .frame(width: max(geo.size.width * left / 100, left > 0 ? 3 : 0))
                }
                .overlay(alignment: .leading) {
                    if let pace {
                        Rectangle()
                            .fill(.white.opacity(0.6))
                            .frame(width: 1, height: 8)
                            .offset(x: max(geo.size.width * pace - 0.5, 0))
                    }
                }
        }
        // Bars move only when the data changes (the refresh mutation is wrapped
        // in withAnimation); on open they're already in place.
        .animation(.easeOut(duration: 0.25), value: left)
        .animation(.easeOut(duration: 0.25), value: pace)
        .frame(height: 4)
    }
}

/// Half-width compact bar in a row's one-line summary: "5h [bar] 77%".
struct MiniBar: View {
    let label: String
    let window: ReadingWindow
    /// Shorten the label ("day"→"d") on crowded lines; the full one goes to
    /// the tooltip. No "fast" tag here — it lives on the title line, and the
    /// fill ending short of the pace tick is the non-color cue.
    var compact = false
    var dimmed = false
    var now: Date = nowProvider()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let pace = window.paceRemaining(now: now)
        let ahead = window.aheadOfPace(now: now)
        HStack(spacing: 5) {
            Text(compact && label != "5h" ? String(label.prefix(1)) : label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
                .help(compact ? label : "")
            UsageBar(left: window.left ?? 0, pace: pace, ahead: ahead, dimmed: dimmed)
                .frame(minWidth: 56, maxWidth: .infinity)
            if let left = window.left {
                Text("\(Int(left.rounded()))%")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(leftColor(left))
                    .contentTransition(reduceMotion ? .opacity
                                       : .numericText(value: left))
            } else {
                Text(window.status ?? "—")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
    }
}

/// Details' last line: "Plan renews Thu, Dec 24 · in 26d" / "ended Oct 10".
func renewalLine(_ renewal: Renewal?, now: Date) -> String? {
    guard let renewal else { return nil }
    let fmt = DateFormatter()
    fmt.dateFormat = "E, MMM d"
    if let next = nextRenewal(date: renewal.date, period: renewal.period, now: now) {
        let days = Int(ceil(next.timeIntervalSince(now) / 86400))
        return "Plan renews \(fmt.string(from: next)) · in \(days)d"
    }
    fmt.dateFormat = "MMM d"
    return "Plan ended \(fmt.string(from: renewal.date))"
}

/// A full window line inside a row's details: label, bar, % left, resets.
struct WindowBar: View {
    let label: String
    let window: ReadingWindow
    var dimmed = false
    var now: Date = nowProvider()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let pace = window.paceRemaining(now: now)
        let ahead = window.aheadOfPace(now: now)
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
                .frame(width: 60, alignment: .leading)
                .lineLimit(1)
                .truncationMode(.tail)
            if let left = window.left {
                UsageBar(left: left, pace: pace, ahead: ahead, dimmed: dimmed)
                Text("\(Int(left.rounded()))% left")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(leftColor(left))
                    .contentTransition(reduceMotion ? .opacity
                                       : .numericText(value: left))
                if ahead {
                    Text("fast")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                }
                Text(relativeReset(window.resetsAt))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
            } else {
                Text(window.status ?? "—")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.6))
                Spacer(minLength: 0)
            }
        }
        .help(pace == nil ? "" : (ahead ? "ahead of pace" : "on pace"))
    }
}

/// Scoped windows ("week · Fable") live in the details area only.
private func isScopedWindow(_ label: String) -> Bool { label.contains("·") }

/// Row/group frames in the "rows" coordinate space → the drag slot math.
private struct RowFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// The scroll viewport's band in the same space → edge auto-scroll.
private struct RowsViewportKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

struct RowView: View {
    let row: UsageRow
    let reduceMotion: Bool
    @ObservedObject var store: Store
    /// --render-states seam: draw the hover state without a pointer.
    var forcedHover = false

    /// Primary (non-scoped) windows on the compact line, up to 3 across.
    private var primary: [(label: String, window: ReadingWindow)] {
        let p = row.windows.filter { !isScopedWindow($0.label) }
        return Array((p.isEmpty ? row.windows : p).prefix(3))
    }

    private var expandable: Bool { row.windows.count > 1 }
    private var isOpen: Bool { store.expandedRows.contains(row.id) }

    private var resetSummary: String {
        row.windows.compactMap { relativeReset($0.window.resetsAt).isEmpty ? nil : relativeReset($0.window.resetsAt) }
            .joined(separator: " · ")
    }

    var body: some View {
        let rowContent = VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ProviderIcon(kind: row.kind)
                Text(row.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                if let caption = row.caption {
                    Text(caption)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
                if let tag = row.staleTag {
                    Text(tag)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.white.opacity(0.12), in: Capsule())
                }
                if let days = row.renewalSoonDays {
                    Text("renews in \(days)d")
                        .font(.system(size: 10))
                        .foregroundStyle(renewalTagUrgent(days) ? .orange : .white.opacity(0.6))
                }
                Spacer(minLength: 0)
                if expandable {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                if let binding = row.binding, let left = binding.window.left {
                    HStack(spacing: 6) {
                        if binding.window.aheadOfPace(now: nowProvider()) {
                            Text("fast")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.orange)
                        }
                        Text(binding.label)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.6))
                        Text("\(Int(left.rounded()))% left")
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                            .foregroundStyle(leftColor(left))
                            .contentTransition(reduceMotion ? .opacity
                                               : .numericText(value: left))
                    }
                }
            }
            if let note = row.note {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .padding(.leading, 24)
            }
            if row.windows.count == 1, let w = row.windows.first {
                WindowBar(label: w.label, window: w.window, dimmed: !row.ok)
                    .padding(.leading, 24)
            } else {
                HStack(spacing: 12) {
                    ForEach(primary.indices, id: \.self) { i in
                        MiniBar(label: primary[i].label, window: primary[i].window,
                                compact: primary.count >= 3, dimmed: !row.ok)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.leading, 24)
            }
            if isOpen {
                VStack(spacing: 4) {
                    ForEach(row.windows.indices, id: \.self) { i in
                        WindowBar(label: row.windows[i].label, window: row.windows[i].window,
                                  dimmed: !row.ok)
                    }
                    if let line = renewalLine(row.renewal, now: nowProvider()) {
                        Text(line)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.6))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.leading, 24)
                .transition(reduceMotion ? .identity : .details)
            }
        }
        .help([row.tooltip, resetSummary].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))

        if store.oneLineAccounts.contains(row.accountID) {
            // One-line form: icon, name, plan caption, headline % — no bar
            // line, no details. A left-click restores the full row.
            Button { if store.drag == nil && !store.clickSuppressed { store.setOneLine(row.accountID, false) } } label: {
                HStack(spacing: 8) {
                    ProviderIcon(kind: row.kind)
                    Text(row.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if let caption = row.caption {
                        Text(caption)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if let binding = row.binding, let left = binding.window.left {
                        HStack(spacing: 6) {
                            Text(binding.label)
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.6))
                            Text("\(Int(left.rounded()))% left")
                                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                                .foregroundStyle(leftColor(left))
                                .contentTransition(reduceMotion ? .opacity
                                                   : .numericText(value: left))
                        }
                    }
                }
            }
            .buttonStyle(PressableStyle())
            .modifier(RowHover())
            .contextMenu {
                Button("Show full") { store.setOneLine(row.accountID, false) }
            }
        } else if expandable {
            Button { if store.drag == nil && !store.clickSuppressed { store.toggleRowDetails(row.id) } } label: { rowContent }
                .buttonStyle(PressableStyle())
                .modifier(RowHover(forced: forcedHover))
                .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 1.0),
                           value: isOpen)
        } else {
            rowContent
        }
    }
}

/// Disclosure header above a provider's rows ("CLAUDE  6"). Only drawn for
/// providers with 2+ visible rows; clicking collapses the group.
struct GroupHeader: View {
    let group: ProviderRowGroup
    let name: String
    @ObservedObject var store: Store

    var body: some View {
        Button { if store.drag == nil && !store.clickSuppressed {
                store.toggleProviderCollapse(group.kind)
            } } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .rotationEffect(.degrees(90))   // only shown while open
                Text(name.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .tracking(0.6)  // 0.06em at 10 pt
                Text("\(group.rows.count)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                Spacer(minLength: 0)
            }
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .modifier(RowHover())
        .accessibilityLabel("\(name), \(group.rows.count) accounts, expanded")
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            Button("Collapse \(name)") { store.setProviderCollapsed(group.kind, true) }
            Button("Collapse all") { store.setAllProvidersCollapsed(true) }
            Button("Expand all") { store.setAllProvidersCollapsed(false) }
        }
    }
}

/// The one row that replaces a collapsed group: best seat's headline, one
/// mini bar per canonical window (or per pool), low/not-read counts.
struct GroupSummaryRow: View {
    let group: ProviderRowGroup
    let name: String
    let reduceMotion: Bool
    @ObservedObject var store: Store

    var body: some View {
        let s = providerGroupSummary(group)
        Button { if store.drag == nil && !store.clickSuppressed {
                store.toggleProviderCollapse(group.kind)
            } } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    ProviderIcon(kind: group.kind)
                    Text(name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text("\(s.count) accounts" + (s.unread > 0 ? " · \(s.unread) not read" : "")
                         + (s.renewalSoonDays.map { " · next renewal in \($0)d" } ?? ""))
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                    if let left = s.bestLeft, let wl = s.bestWindowLabel {
                        HStack(spacing: 6) {
                            Text(wl)
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.6))
                            Text("\(Int(left.rounded()))% left")
                                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                                .foregroundStyle(leftColor(left))
                                .contentTransition(reduceMotion ? .opacity
                                                   : .numericText(value: left))
                            if let t = s.bestTitle {
                                Text("· \(t)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.6))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                HStack(spacing: 12) {
                    ForEach(s.minis.indices, id: \.self) { i in
                        MiniBar(label: s.minis[i].label, window: s.minis[i].window,
                                compact: s.minis.count >= 3)
                            .frame(maxWidth: .infinity)
                    }
                    if s.low > 0 {
                        Text("\(s.low) low")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.leading, 24)
            }
        }
        .buttonStyle(PressableStyle())
        .modifier(RowHover())
        .accessibilityLabel("\(name), \(s.count) accounts, collapsed")
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            Button("Expand \(name)") { store.setProviderCollapsed(group.kind, false) }
            Button("Collapse all") { store.setAllProvidersCollapsed(true) }
            Button("Expand all") { store.setAllProvidersCollapsed(false) }
        }
    }
}

/// Header + rows + footer: shared by the notch panel and the status-item fallback.
struct PanelContent: View {
    @ObservedObject var store: Store
    let expanded: Bool
    let reduceMotion: Bool
    /// Height of the hardware notch; the header sits just below it while the
    /// black shape covers it, so the panel reads as one piece with the notch.
    var topPad: CGFloat = 0
    var maxPanelHeight: CGFloat = .infinity
    var onSettings: () -> Void = {}

    /// Natural height of the rows section, measured offscreen (in-tree measurement
    /// is polluted by the collapsed frame's 32 pt proposal).
    var rowsNatural: CGFloat = 0

    /// Everything except the rows — notch pad, header, divider — costs ~76 pt;
    /// the rest is the scroll budget.
    private var rowsCap: CGFloat {
        maxPanelHeight == .infinity ? .infinity : max(maxPanelHeight - 76, 60)
    }

    private var rowsStack: some View {
        usageRowsStack(store: store, expanded: expanded, reduceMotion: reduceMotion)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Usage")
                    .font(.system(size: 13, weight: .semibold))
                    .contextMenu {
                        Button("Collapse all") { store.setAllProvidersCollapsed(true) }
                        Button("Expand all") { store.setAllProvidersCollapsed(false) }
                    }
                Spacer(minLength: 0)
                Text(store.checkedAgoText)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.6))
                Button(action: { Task { await store.refresh() } }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        // A faster spinner reads as faster loading.
                        .symbolEffect(.rotate, options: .speed(1.5),
                                      isActive: store.showSpinner)
                        .hoverPill()
                }
                .buttonStyle(PressableStyle(iconOnly: true))
                .help("Read every account now")
                Button(action: onSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11, weight: .medium))
                        .hoverPill()
                }
                .buttonStyle(PressableStyle(iconOnly: true))
                .help("Settings")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider().overlay(.white.opacity(0.15))

            ScrollViewReader { proxy in
                Group {
                    if rowsNatural > rowsCap {
                        ScrollView { rowsStack }
                            .frame(height: rowsCap)
                    } else {
                        rowsStack
                    }
                }
                .coordinateSpace(name: "rows")
                .background(GeometryReader { g in
                    Color.clear.preference(key: RowsViewportKey.self,
                                           value: g.frame(in: .named("rows")))
                })
                .onPreferenceChange(RowsViewportKey.self) { store.rowsViewport = $0 }
                .onAppear { store.scrollProxy = proxy }
                .onDisappear { store.scrollProxy = nil }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .foregroundStyle(.white)
        .padding(.top, topPad)
    }
}

/// Two compact columns ("5-HOUR", "WEEKLY") summarising the visible Claude
/// seats — shown only when there are 2+ visible Claude accounts.
struct ClaudeSummaryStrip: View {
    let lines: [ClaudeSummaryLine]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            ForEach(lines, id: \.kind) { line in
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.kind.uppercased())
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .tracking(0.6)  // 0.06em at 10 pt
                    if let left = line.bestLeft {
                        Text("best \(line.bestLabel ?? "?") \(Int(left.rounded()))%")
                            .contentTransition(reduceMotion ? .opacity
                                               : .numericText(value: left))
                    } else {
                        Text("no readable seats")
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    if line.underThreshold > 0 {
                        Text("\(line.underThreshold) low")
                            .foregroundStyle(.orange)
                            .contentTransition(reduceMotion ? .opacity : .numericText())
                    }
                    if line.unread > 0 {
                        Text("\(line.unread) not read")
                            .foregroundStyle(.white.opacity(0.6))
                            .contentTransition(reduceMotion ? .opacity : .numericText())
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
        .foregroundStyle(.white.opacity(0.7))
        Divider().overlay(.white.opacity(0.15))
    }
}

/// Collapse/expand transition for group contents: outgoing fades in 0.08 s,
/// incoming over 0.12 s ease-out; the height moves on the group's 0.22 spring.
private var groupSwap: AnyTransition {
    .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.12)),
                removal: .opacity.animation(.easeOut(duration: 0.08)))
}

@MainActor
func usageRowsStack(store: Store, expanded: Bool, reduceMotion: Bool) -> some View {
    VStack(spacing: 10) {
        let summary = claudeSummary(accounts: store.accounts, records: store.records)
        if !summary.isEmpty && !store.collapsedProviders.contains("claude") {
            ClaudeSummaryStrip(lines: summary)
        }
        if store.rows.isEmpty {
            Text(store.loaded ? "no sources read" : "reading…")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.6))
                .padding(.vertical, 12)
        } else {
            let groups = rowGroups(store.rows)
            let groupHeights = groups.map {
                store.rowFrames["group:\($0.kind)"]?.height ?? 80
            }
            ForEach(Array(groups.enumerated()), id: \.element.kind) { gi, g in
                let name = store.providerDisplayName(g.kind)
                let gKey = "group:\(g.kind)"
                // Row reorder only makes sense when the group's rows are
                // distinct accounts (a pool's rows share one account).
                let multiAccount = Set(g.rows.map(\.accountID)).count > 1
                if g.collapsible {
                    if store.collapsedProviders.contains(g.kind) {
                        GroupSummaryRow(group: g, name: name,
                                        reduceMotion: reduceMotion, store: store)
                            .modifier(ReorderGesture(
                                key: gKey, kind: g.kind, index: gi, isGroup: true,
                                heights: groupHeights, reduceMotion: reduceMotion,
                                mode: .full, store: store))
                            .id(gKey)
                            .background(GeometryReader { geo in
                                Color.clear.preference(
                                    key: RowFramesKey.self,
                                    value: [gKey: geo.frame(in: .named("rows"))])
                            })
                            .transition(reduceMotion ? .opacity : groupSwap)
                    } else {
                        VStack(spacing: 10) {
                            GroupHeader(group: g, name: name, store: store)
                                .modifier(ReorderGesture(
                                    key: gKey, kind: g.kind, index: gi, isGroup: true,
                                    heights: groupHeights, reduceMotion: reduceMotion,
                                    mode: .gestureOnly, store: store))
                            ForEach(Array(g.rows.enumerated()), id: \.element.id) { ri, r in
                                let rowHeights = g.rows.map {
                                    store.rowFrames[$0.id]?.height ?? 58
                                }
                                RowView(row: r, reduceMotion: reduceMotion, store: store)
                                    .id(r.id)
                                    .background(GeometryReader { geo in
                                        Color.clear.preference(
                                            key: RowFramesKey.self,
                                            value: [r.id: geo.frame(in: .named("rows"))])
                                    })
                                    .modifier(ReorderGesture(
                                        key: multiAccount ? r.id : gKey,
                                        kind: g.kind, index: multiAccount ? ri : gi,
                                        isGroup: !multiAccount,
                                        heights: multiAccount ? rowHeights : groupHeights,
                                        reduceMotion: reduceMotion,
                                        mode: multiAccount ? .full : .gestureOnly,
                                        store: store))
                                    .contextMenu {
                                        Button("Collapse \(name)") {
                                            store.setProviderCollapsed(g.kind, true)
                                        }
                                    }
                            }
                        }
                        .modifier(ReorderGesture(
                            key: gKey, kind: g.kind, index: gi, isGroup: true,
                            heights: groupHeights, reduceMotion: reduceMotion,
                            mode: .visualsOnly, store: store))
                        .id(gKey)
                        .background(GeometryReader { geo in
                            Color.clear.preference(
                                key: RowFramesKey.self,
                                value: [gKey: geo.frame(in: .named("rows"))])
                        })
                        .transition(reduceMotion ? .opacity : groupSwap)
                    }
                } else {
                    ForEach(g.rows) { r in
                        RowView(row: r, reduceMotion: reduceMotion, store: store)
                            .id(gKey).id(r.id)
                            .background(GeometryReader { geo in
                                Color.clear.preference(
                                    key: RowFramesKey.self,
                                    value: [gKey: geo.frame(in: .named("rows"))])
                            })
                            .modifier(ReorderGesture(
                                key: gKey, kind: g.kind, index: gi, isGroup: true,
                                heights: groupHeights, reduceMotion: reduceMotion,
                                mode: .full, store: store))
                            .contextMenu {
                                let oneLine = store.oneLineAccounts.contains(r.accountID)
                                Button(oneLine ? "Show full" : "Show as one line") {
                                    store.setOneLine(r.accountID, !oneLine)
                                }
                            }
                    }
                }
            }
            .onPreferenceChange(RowFramesKey.self) { store.rowFrames = $0 }
            .animation(reduceMotion ? .linear(duration: 0.15)
                       : .spring(response: 0.22, dampingFraction: 1.0),
                       value: store.collapsedProviders)
        }
    }
}

/// Collapse decision for a click inside the panel window (window coords,
/// bottom-left origin): collapse on any click outside the visible shape, or
/// inside the top strip where the hardware notch still covers the window.
func panelClickOutsideShape(pt: CGPoint, shape: CGRect,
                            windowHeight: CGFloat, notchHeight: CGFloat) -> Bool {
    !shape.contains(pt) || pt.y > windowHeight - notchHeight
}

/// Root for the notch panel: a black shape that is exactly the notch when collapsed
/// and grows into the panel when expanded.
struct PanelRoot: View {
    @ObservedObject var store: Store
    @ObservedObject var panelState: PanelState
    private var notchSize: CGSize { panelState.notchSize }
    private var maxHeight: CGFloat { panelState.maxPanelHeight }


    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // ui-motion Q1: user-initiated, many times a day — snappy, no overshoot,
    // asymmetric (the system's response is the fast direction).
    private var spring: Animation {
        .spring(response: panelState.expanded ? 0.22 : 0.16, dampingFraction: 1.0)
    }

    var body: some View {
        // The shape grows out of the notch: width and height spring together from
        // notchSize to (420, measured content), anchored top-center; the content
        // fades in on the same spring.
        let shapeW = panelState.expanded ? 420 : notchSize.width
        let contentH = panelState.page == .main ? panelState.measuredContentHeight : panelState.settingsHeight
        let shapeH = panelState.expanded ? min(contentH, maxHeight) : notchSize.height
        let pageSpring = Animation.spring(response: 0.24, dampingFraction: 1.0)
        VStack(spacing: 0) {
            ZStack {
                // Short move + crossfade + blur on the incoming page; the
                // outgoing page stops hit-testing immediately (no clicks can
                // land on a page mid-transition — the old back-button issue).
                PanelContent(store: store, expanded: panelState.expanded, reduceMotion: reduceMotion,
                             topPad: notchSize.height, maxPanelHeight: maxHeight,
                             onSettings: { panelState.page = .settings },
                             rowsNatural: panelState.rowsNatural)
                    .frame(width: 420)
                    .offset(x: reduceMotion || panelState.page == .main ? 0 : -24)
                    .opacity(panelState.page == .main ? 1 : 0)
                    .blur(radius: reduceMotion || panelState.page == .main ? 0 : 2)
                    .allowsHitTesting(panelState.page == .main)
                SettingsView(store: store, expanded: panelState.expanded,
                             topPad: notchSize.height,
                             onBack: { panelState.page = .main },
                             onBackFrame: { panelState.backButtonFrame = $0 })
                    .frame(width: 420)
                    .offset(x: reduceMotion || panelState.page == .settings ? 0 : 24)
                    .opacity(panelState.page == .settings ? 1 : 0)
                    .blur(radius: reduceMotion || panelState.page == .settings ? 0 : 2)
                    .allowsHitTesting(panelState.page == .settings)
            }
            .animation(reduceMotion ? .linear(duration: 0.15) : pageSpring, value: panelState.page)
            // Text never trails the shrinking shape: in over the first 0.12 s
            // of the open, out in 0.08 s on close.
            .opacity(panelState.expanded ? 1 : 0)
            .animation(reduceMotion ? .linear(duration: 0.15)
                       : (panelState.expanded ? .easeOut(duration: 0.12)
                                              : .easeOut(duration: 0.08)),
                       value: panelState.expanded)
                .frame(width: shapeW, height: shapeH, alignment: .top)
                .background(
                    UnevenRoundedRectangle(
                        cornerRadii: .init(
                            bottomLeading: panelState.expanded ? 20 : 10,
                            bottomTrailing: panelState.expanded ? 20 : 10
                        )
                    )
                    .fill(.black)
                )
                .clipped()
                .overlay(
                    GeometryReader { g in
                        Color.clear.preference(key: ShapeFrameKey.self, value: g.frame(in: .global))
                    }
                )
                .scaleEffect(
                    !panelState.expanded && panelState.hovered && !reduceMotion ? 1.03 : 1,
                    anchor: .top
                )
                .animation(
                    reduceMotion ? .linear(duration: 0.15) : spring,
                    value: panelState.expanded
                )
                // Collapsing rows changes the measured height; the shape follows
                // on the open spring so it resizes without clipping.
                .animation(reduceMotion ? nil
                           : .spring(response: 0.22, dampingFraction: 1.0),
                           value: panelState.measuredContentHeight)
                .animation(.spring(response: 0.15, dampingFraction: 1.0), value: panelState.hovered)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onPreferenceChange(ShapeFrameKey.self) { panelState.shapeFrame = $0 }
    }
}
