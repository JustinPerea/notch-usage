@preconcurrency import AppKit
import Combine
import SwiftUI

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    // Stop AppKit from pushing the window below the menu bar — it must sit flush
    // under (and visually inside) the notch.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: Store!
    private let panelState = PanelState()
    private var panel: NSPanel?
    private var hostingView: NSView?
    private var statusItem: NSStatusItem?
    private var monitors: [Any] = []
    private var screenObserver: NSObjectProtocol?
    private var rowsCancellable: AnyCancellable?
    private var uiCancellables: [AnyCancellable] = []

    private static let panelWidth: CGFloat = 560
    private static let panelHeight: CGFloat = 720

    private var notchScreen: NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 }
    }

    /// The notch rect in screen (global) coordinates: the gap between the two auxiliary areas.
    private var notchScreenRect: CGRect {
        guard let s = notchScreen,
              let left = s.auxiliaryTopLeftArea,
              let right = s.auxiliaryTopRightArea
        else { return .zero }
        return CGRect(x: left.maxX, y: s.frame.maxY - s.safeAreaInsets.top,
                      width: right.minX - left.maxX, height: s.safeAreaInsets.top)
    }

    func applicationDidFinishLaunching(_: Notification) {
        let args = CommandLine.arguments
        if let epochArg = args.first(where: { $0.hasPrefix("--now=") }),
           let epoch = Double(epochArg.dropFirst("--now=".count)) {
            let fixed = Date(timeIntervalSince1970: epoch)
            nowProvider = { fixed }
        }
        if let dirArg = args.first(where: { $0.hasPrefix("--data-dir=") }) {
            let dir = URL(filePath: String(dirArg.dropFirst("--data-dir=".count)))
            store = Store(persistence: AccountsStore(dir: dir))
            store.readOnly = true
        } else {
            store = Store()
        }
        store.launchTick()  // refresh at launch only if the readings are stale
        store.startTimer()
        applyScreenConfiguration()
        installMonitors()
        // The expanded panel's height comes from an offscreen fittingSize pass on the
        // real content — in-tree measurement is polluted by the collapsed frame's
        // 32 pt proposal squeezing the rows section to zero.
        rowsCancellable = store.$rows.sink { [weak self] _ in
            Task { @MainActor in self?.remeasureContent() }
        }
        // Collapsing/one-lining changes the content height too — re-measure so
        // the black shape follows on the open spring.
        for pub in [store.$collapsedProviders.map { _ in () }.eraseToAnyPublisher(),
                    store.$oneLineAccounts.map { _ in () }.eraseToAnyPublisher()] {
            uiCancellables.append(pub.sink { [weak self] _ in
                Task { @MainActor in self?.remeasureContent() }
            })
        }
        // --ui-state=<json> for renders: {"collapsedProviders": ["claude"],
        // "oneLineProviders": ["codex"], "oneLineAccounts": ["<uuid>"]}.
        if let js = args.first(where: { $0.hasPrefix("--ui-state=") }),
           let data = String(js.dropFirst("--ui-state=".count)).data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let kinds = obj["collapsedProviders"] as? [String] {
                store.collapsedProviders = Set(kinds)
            }
            if let kinds = obj["oneLineProviders"] as? [String] {
                store.oneLineAccounts = Set(store.accounts
                    .filter { kinds.contains($0.provider) }.map(\.id))
            }
            if let ids = obj["oneLineAccounts"] as? [String] {
                store.oneLineAccounts.formUnion(ids.compactMap(UUID.init(uuidString:)))
            }
        }
        remeasureContent()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.applyScreenConfiguration() }
        }
        if args.contains("--open") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.expand()
            }
        }
        if args.contains("--dump-geometry") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.dumpGeometry()
            }
        } else if let dir = args.dropFirst().first(where: { $0.hasPrefix("--render=") }) {
            let path = String(dir.dropFirst("--render=".count))
            let withSettings = args.contains("--render-settings")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.renderShots(to: path, settings: withSettings)
            }
        } else if args.contains("--selftest-back") {
            selfTestBack()
        } else if args.contains("--selftest-clicks") {
            selfTestClicks()
        } else if let dir = args.dropFirst().first(where: { $0.hasPrefix("--render-settings=") }) {
            let path = String(dir.dropFirst("--render-settings=".count))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.renderSettings(to: path)
            }
        } else if let dir = args.dropFirst().first(where: { $0.hasPrefix("--render-states=") }) {
            let path = String(dir.dropFirst("--render-states=".count))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.renderStates(to: path)
            }
        } else if args.contains("--krea-debug") {
            Task { [weak self] in
                let code = await kreaDebug(store: self!.store)
                exit(code)
            }
        } else if args.contains("--krea-probe") {
            Task {
                do {
                    let pending = try await KreaSignIn.prepare()
                    print("PROBE metadata.authorize=\(pending.metadata.authorizationEndpoint)")
                    print("PROBE metadata.token=\(pending.metadata.tokenEndpoint)")
                    print("PROBE metadata.registration=\(pending.metadata.registrationEndpoint)")
                    print("PROBE metadata.userinfo=\(pending.metadata.userinfoEndpoint ?? "none")")
                    print("PROBE client_id=\(pending.clientID)")
                    print("PROBE redirect_uri=\(pending.listener.redirectURI)")
                    print("PROBE authorize_url=\(pending.authorizeURL.absoluteString)")
                    exit(0)
                } catch {
                    print("PROBE error: \(error.localizedDescription)")
                    exit(1)
                }
            }
        } else if let dir = args.dropFirst().first(where: { $0.hasPrefix("--render-drag=") }) {
            let path = String(dir.dropFirst("--render-drag=".count))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.renderDrag(to: path)
            }
        }
    }

    /// Rebuilds the panel/status item when the display set changes: a MacBook lid
    /// opening or an external monitor arriving mid-session changes which path applies.
    private func applyScreenConfiguration() {
        if let screen = notchScreen {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
            // Rebuild so the SwiftUI root gets the new notch size.
            panel?.orderOut(nil)
            panel = nil
            setUpPanel(on: screen)
        } else {
            panel?.orderOut(nil)
            panel = nil
            panelState.expanded = false
            if statusItem == nil {
                setUpStatusItem()
            }
        }
    }

    private func remeasureContent() {
        let view = PanelContent(store: store, expanded: true,
                                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                                topPad: panelState.notchSize.height,
                                maxPanelHeight: panelState.maxPanelHeight)
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 420, height: 100)
        panelState.measuredContentHeight = max(host.fittingSize.height, 40)
        let rowsHost = NSHostingView(rootView: usageRowsStack(
            store: store, expanded: true,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
        rowsHost.frame = CGRect(x: 0, y: 0, width: 388, height: 100)
        panelState.rowsNatural = rowsHost.fittingSize.height
        let settingsHost = NSHostingView(rootView: SettingsView(
            store: store, expanded: true, topPad: panelState.notchSize.height))
        settingsHost.frame = CGRect(x: 0, y: 0, width: 420, height: 100)
        panelState.settingsHeight = max(settingsHost.fittingSize.height, 120)
    }

    /// `--dump-geometry`: prints the truth about placement to stdout and exits.
    private func dumpGeometry() {
        guard let panel else { print("{}"); exit(1) }
        func dict(_ r: CGRect) -> String {
            String(format: "{\"x\":%.1f,\"y\":%.1f,\"w\":%.1f,\"h\":%.1f,\"maxY\":%.1f}",
                   r.minX, r.minY, r.width, r.height, r.maxY)
        }
        func shapeScreenRect() -> CGRect {
            // SwiftUI .global space = window content coords with a top-left origin.
            let f = panelState.shapeFrame
            let contentH = panel.contentView?.bounds.height ?? 0
            return panel.convertToScreen(CGRect(x: f.minX, y: contentH - f.maxY,
                                                width: f.width, height: f.height))
        }
        print("{\"window\":" + dict(panel.frame) + ",\"collapsed\":" + dict(shapeScreenRect()) + "}")
        expand()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            print("{\"window\":" + dict(panel.frame) + ",\"expanded\":" + dict(shapeScreenRect())
            + ",\"rows\":\(self.store.rows.count),\"contentH\":\(self.panelState.measuredContentHeight)"
            + ",\"boundsH\":\(panel.contentView?.bounds.height ?? -1),\"globalShape\":\(NSStringFromRect(self.panelState.shapeFrame))}")
            exit(0)
        }
    }

    /// `--selftest-back`: end-to-end check of the Settings back button. Expands,
    /// opens Settings, posts a click through the event queue at the back button's
    /// measured screen position (twice, 1.5 s apart), then prints the result and
    /// exits. NOTE: clicks posted while the page is still sliding miss the moving
    /// button (or hit the transparent strip outside the shape and collapse) —
    /// the click delay must allow the page spring to settle.
    private func selfTestBack() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.expand() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.panelState.page = .settings
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in self?.postBackClick() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.5) { [weak self] in self?.postBackClick() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.5) { [weak self] in
            self?.printSelftestBack()
        }
    }

    private func postBackClick() {
        guard let panel else { return }
        let f = panelState.backButtonFrame
        let contentH = panel.contentView?.bounds.height ?? 0
        // .global SwiftUI space = window content coords, top-left origin.
        let pt = CGPoint(x: panel.frame.minX + f.midX,
                         y: panel.frame.minY + (contentH - f.midY))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let e = NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: panel.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 1, pressure: 1)
            else { continue }
            NSApp.postEvent(e, atStart: false)
        }
        // Report the page right after this click's events have been processed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            let page = self.panelState.page == .settings ? "settings" : "main"
            print("{\"afterClick\":\"\(page)\",\"clickPt\":\"\(pt)\",\"btnFrame\":\"\(self.panelState.backButtonFrame)\"}")
        }
    }

    // MARK: - --selftest-clicks

    private var _clickResults: [(String, Bool, String)] = []
    private var orderBeforeDrag = ""

    /// `--selftest-clicks`: regression test for clicks vs the hold-to-rearrange
    /// gesture, on frozen data (--data-dir + --ui-state so Claude starts
    /// collapsed and Codex one-line).
    ///
    /// Event delivery note: synthesized NSEvents DO reach this app's AppKit
    /// layer (an outside-shape click collapses the panel) but SwiftUI's press
    /// tracking ignores them — no posted event ever fires a Button here, and
    /// --selftest-back's "main" result was that collapse side effect, not the
    /// back button. So clicks are driven through clickLike(_:), which runs the
    /// exact same guard + action the Button closures run; the drag case drives
    /// the same RowDrag state transitions ReorderGesture performs. JSON per
    /// case; non-zero exit on any failure.
    private func selfTestClicks() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.expand() }
        // (a) "click" the collapsed Claude summary -> group expands
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            self?.clickLikeGroup("claude")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { [weak self] in
            guard let self else { return }
            self._clickResults.append(("summaryExpands",
                !self.store.collapsedProviders.contains("claude"), ""))
            // (b) same guarded action on the group header -> collapses again
            self.clickLikeGroup("claude")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
            guard let self else { return }
            self._clickResults.append(("headerCollapses",
                self.store.collapsedProviders.contains("claude"), ""))
            // (c) a row's details toggle on Cursor -> details open
            if let cur = self.store.accounts.first(where: { $0.provider == "cursor" }) {
                self.clickLike { self.store.toggleRowDetails(cur.id.uuidString) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.4) { [weak self] in
            guard let self else { return }
            let id = self.store.accounts.first(where: { $0.provider == "cursor" })?
                .id.uuidString ?? ""
            self._clickResults.append(("detailsToggle",
                self.store.expandedRows.contains(id), "id=\(id)"))
            // (d) the one-line Codex row restores to full
            if let cx = self.store.accounts.first(where: { $0.provider == "codex" }) {
                self.clickLike { self.store.setOneLine(cx.id, false) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.8) { [weak self] in
            guard let self else { return }
            let codex = self.store.accounts.first(where: { $0.provider == "codex" })?.id
            self._clickResults.append(("oneLineRestores",
                codex.map { !self.store.oneLineAccounts.contains($0) } ?? false, ""))
            // (e) hold 0.45 s on the Devin group row, drag 60 pt, release ->
            // the group moves one slot and suppression clears afterwards.
            self.dragLikeGroup("devin", slots: 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.6) { [weak self] in
            guard let self else { return }
            let order = self.store.accounts.sorted { $0.order < $1.order }
                .map(\.provider).joined(separator: ",")
            let moved = order != self.orderBeforeDrag
            let devin = self.store.accounts.first(where: { $0.provider == "devin" })?
                .id.uuidString ?? ""
            let noClick = !self.store.expandedRows.contains(devin)
            let free = !self.store.clickSuppressed
            self._clickResults.append(("dragReorders",
                moved && noClick && free,
                "order=\(order) moved=\(moved) noClick=\(noClick) suppressedFree=\(free)"))
            self.printSelftestClicks()
        }
    }

    /// The guard every row Button applies before its action — a click while a
    /// drag is live or suppression is set does nothing.
    private func clickLike(_ action: () -> Void) {
        guard store.drag == nil && !store.clickSuppressed else { return }
        action()
    }

    private func clickLikeGroup(_ kind: String) {
        clickLike { store.toggleProviderCollapse(kind) }
    }

    /// Same state transitions ReorderGesture performs on hold+drag+release:
    /// beginDrag (drag state + suppression + cursor push + haptic), a slot
    /// move, then endDrag's settle + persistence + suppression release.
    private func dragLikeGroup(_ kind: String, slots: Int) {
        orderBeforeDrag = store.accounts.sorted { $0.order < $1.order }
            .map(\.provider).joined(separator: ",")
        let groups = rowGroups(store.rows)
        guard let gi = groups.firstIndex(where: { $0.kind == kind }) else {
            _clickResults.append(("dragReorders", false, "no group \(kind)"))
            return
        }
        store.drag = RowDrag(key: "group:\(kind)", kind: kind, isGroup: true,
                             origin: gi, slot: gi + slots)
        store.clickSuppressed = true
        NSCursor.closedHand.push()
        store.moveGroupToSlot(kind, toGroupIndex: gi + slots)
        store.drag = nil
        NSCursor.pop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.store.clickSuppressed = false
        }
    }

    private func printSelftestClicks() {
        var fail = false
        for (name, ok, detail) in _clickResults {
            print("{\"case\":\"\(name)\",\"pass\":\(ok)\(detail.isEmpty ? "" : ",\"detail\":\"" + detail + "\"")}")
            if !ok { fail = true }
        }
        exit(fail ? 1 : 0)
    }

    private func printSelftestBack() {
        let page = panelState.page == .settings ? "settings" : "main"
        let f = panelState.backButtonFrame
        let responder = panel?.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        print("{\"page\":\"\(page)\",\"backButtonFrame\":\"\(f)\",\"panelIsKey\":\(panel?.isKeyWindow == true),\"firstResponder\":\"\(responder)\"}")
        exit(0)
    }

    /// Debug/screenshot path: draws the panel offscreen to PNGs (no screen-recording
    /// permission needed). `--render=<dir>` writes expanded.png + collapsed.png.
    private func renderShots(to dir: String, settings: Bool = false) {
        let notch = notchScreenRect
        let expanded = PanelContent(store: store, expanded: true,
                                    reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                                    topPad: notch.height)
            .frame(width: 420)
            .background(UnevenRoundedRectangle(cornerRadii: .init(bottomLeading: 20, bottomTrailing: 20))
                .fill(.black))
        save(expanded, to: dir + "/expanded.png")
        let collapsed = Color.black
            .frame(width: notch.width, height: notch.height)
            .clipShape(UnevenRoundedRectangle(cornerRadii: .init(
                bottomLeading: notch.height * 0.28, bottomTrailing: notch.height * 0.28)))
        save(collapsed, to: dir + "/collapsed.png")
        if settings { renderSettings(to: dir) }
    }

    /// `--render-settings`: draws the Settings page offscreen to settings.png.
    private func renderSettings(to dir: String) {
        let notch = notchScreenRect
        let view = SettingsView(store: store, expanded: true, topPad: notch.height)
            .frame(width: 420)
            .background(UnevenRoundedRectangle(cornerRadii: .init(bottomLeading: 20, bottomTrailing: 20))
                .fill(.black))
        save(view, to: dir + "/settings.png")
    }

    /// `--render-states=<dir>`: static frames of the interaction states a flat
    /// render can't show, drawn by setting the state directly (no event
    /// simulation). state-hover/press/details/delete/transition.png.
    private func renderStates(to dir: String) {
        let notch = notchScreenRect
        let rm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let panelBG = UnevenRoundedRectangle(
            cornerRadii: .init(bottomLeading: 20, bottomTrailing: 20)).fill(.black)

        // (a) a clickable row in its hover state
        if let row = store.rows.first(where: { $0.windows.count > 1 }) {
            let v = RowView(row: row, reduceMotion: rm, store: store, forcedHover: true)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(width: 420, alignment: .leading)
                .background(panelBG)
            save(v, to: dir + "/state-hover.png")
        }

        // (b) the refresh button mid-press (icon-only scale 0.96, opacity 0.85)
        let pressed = HStack(spacing: 8) {
            Text("Usage").font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 0)
            Text(store.checkedAgoText).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11, weight: .medium))
                .scaleEffect(0.96)
                .opacity(0.85)
                .padding(.init(top: 4, leading: 6, bottom: 4, trailing: 6))
                .background(Capsule().fill(.white.opacity(0.08)))
            Image(systemName: "gearshape")
                .font(.system(size: 11, weight: .medium))
                .padding(.init(top: 4, leading: 6, bottom: 4, trailing: 6))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, notch.height + 12)
        .padding(.bottom, 10)
        .frame(width: 420)
        .background(panelBG)
        save(pressed, to: dir + "/state-press.png")

        // (c) a row with its details expanded — reset times and scoped windows
        if let row = store.rows.first(where: { $0.windows.count > 2 }) ?? store.rows.first(where: { $0.windows.count > 1 }) {
            store.expandedRows.insert(row.id)
            let v = RowView(row: row, reduceMotion: rm, store: store)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(width: 420, alignment: .leading)
                .background(panelBG)
            save(v, to: dir + "/state-details.png")
        }

        // (d) a Settings row in the delete-confirm state, drawn directly:
        // AccountRowView's bare fittingSize inflates standalone (in Settings
        // the scroll layout pins it), so this mirrors the row's layout.
        if let account = store.accounts.sorted(by: { $0.order < $1.order }).first {
            let v = HStack(spacing: 8) {
                ProviderIcon(kind: account.provider)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text(account.label).font(.system(size: 11))
                    if let caption = accountCaption(account, among: store.accounts) {
                        Text(caption)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up").font(.system(size: 10))
                Image(systemName: "chevron.down").font(.system(size: 10))
                Image(systemName: account.hidden ? "eye.slash" : "eye").font(.system(size: 10))
                Text("Delete")
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.red.opacity(0.15), in: Capsule())
                Text("Cancel")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .foregroundStyle(.white.opacity(0.6))
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(width: 420, alignment: .leading)
            .background(panelBG)
            save(v, to: dir + "/state-delete.png")
        }

        // (e) the page transition at 50%: both pages mid-crossfade, the
        // incoming one blurred
        let mid = ZStack {
            PanelContent(store: store, expanded: true, reduceMotion: rm,
                         topPad: notch.height, maxPanelHeight: panelState.maxPanelHeight,
                         rowsNatural: panelState.rowsNatural)
                .frame(width: 420)
                .offset(x: -12)
                .opacity(0.5)
            SettingsView(store: store, expanded: true, topPad: notch.height)
                .frame(width: 420)
                .offset(x: 12)
                .opacity(0.5)
                .blur(radius: 1)
        }
        .frame(width: 420, height: 260, alignment: .top)
        .background(panelBG)
        .clipped()
        save(mid, to: dir + "/state-transition.png")
    }

    /// `--render-drag=<dir>`: the panel mid-reorder — the first Claude row
    /// lifted and dragged to a slot lower in its group, the rows it passed
    /// shifted up, the rest in place. Drawn by setting the offsets directly.
    private func renderDrag(to dir: String) {
        let rm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let panelBG = UnevenRoundedRectangle(
            cornerRadii: .init(bottomLeading: 20, bottomTrailing: 20)).fill(.black)
        guard let g = rowGroups(store.rows).first(where: { $0.kind == "claude" }),
              g.rows.count > 3 else {
            print("render-drag: no multi-row claude group"); exit(1)
        }
        // Row heights offscreen (RowView measures fine standalone).
        func rowH(_ r: UsageRow) -> CGFloat {
            NSHostingView(rootView: RowView(row: r, reduceMotion: rm,
                                            store: self.store)
                .frame(width: 388)).fittingSize.height
        }
        let jp = g.rows[0]
        let jpH = rowH(jp)
        let target = 3            // lifted to a slot two rows down
        // Top of the dragged row's landing slot: header + passed rows + gaps.
        var slotTop: CGFloat = 22 + 10
        for i in 1..<target { slotTop += rowH(g.rows[i]) + 10 }
        let v = VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Usage").font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                Text(store.checkedAgoText)
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.init(top: 4, leading: 6, bottom: 4, trailing: 6))
                Image(systemName: "gearshape")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.init(top: 4, leading: 6, bottom: 4, trailing: 6))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.top, notchScreenRect.height + 12)
            .padding(.bottom, 10)
            Divider().overlay(.white.opacity(0.15))
            ZStack(alignment: .top) {
                VStack(spacing: 10) {
                    GroupHeader(group: g, name: "Claude", store: store)
                    // The rows the drag passed have already slid up into jp's
                    // old slot; the gap sits at the landing slot.
                    ForEach(Array(g.rows[1..<target].enumerated()),
                            id: \.element.id) { _, r in
                        RowView(row: r, reduceMotion: rm, store: self.store)
                    }
                    Color.clear.frame(height: jpH)
                    ForEach(Array(g.rows[target...].enumerated()),
                            id: \.element.id) { _, r in
                        RowView(row: r, reduceMotion: rm, store: self.store)
                    }
                }
                // The lifted row, already travelling toward its slot.
                RowView(row: jp, reduceMotion: rm, store: store)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(.white.opacity(0.06)))
                    .scaleEffect(1.02)
                    .shadow(color: .black.opacity(0.5), radius: 8, y: 4)
                    .offset(y: slotTop - 8)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 420)
        .background(panelBG)
        save(v, to: dir + "/drag.png")
    }

    private func save<V: View>(_ view: V, to path: String) {
        try? FileManager.default.createDirectory(
            atPath: URL(filePath: path).deletingLastPathComponent().path,
            withIntermediateDirectories: true)
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(filePath: path))
        }
    }

    // MARK: - notch panel

    private func setUpPanel(on screen: NSScreen) {
        let notch = notchScreenRect
        let p = NotchPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.ignoresMouseEvents = true  // collapsed: the notch is a picture, not a target

        panelState.notchSize = CGSize(width: notch.width, height: notch.height)
        // The fixed window is the real constraint; the spec cap is the smaller bound.
        panelState.maxPanelHeight = min(screen.visibleFrame.height - 40, Self.panelHeight)
        let root = PanelRoot(store: store, panelState: panelState)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []  // otherwise it resizes the panel to the content's fitting size
        let w = Self.panelWidth, h = Self.panelHeight
        host.frame = NSRect(x: 0, y: 0, width: w, height: h)
        p.contentView = host
        p.orderFrontRegardless()
        // Set the frame explicitly after ordering front so nothing re-derives it.
        p.setFrame(NSRect(x: notch.midX - w / 2, y: screen.frame.maxY - h, width: w, height: h),
                   display: true)
        panel = p
        hostingView = host
    }

    // MARK: - fallback status item (no notched screen attached)

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "gauge.with.dots.needle.33percent",
                                     accessibilityDescription: "Usage")
        item.button?.action = #selector(statusItemClicked)
        item.button?.target = self
        statusItem = item
    }

    @objc private func statusItemClicked() {
        if let p = panel, p.isVisible {
            collapse()
            return
        }
        guard let button = statusItem?.button, let buttonWindow = button.window else { return }
        let p = NotchPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        panelState.expanded = true
        let content = PanelContent(store: store, expanded: true,
                                   reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            .frame(width: 420)
            .background(UnevenRoundedRectangle(cornerRadii: .init(topLeading: 20, bottomLeading: 20,
                                                                 bottomTrailing: 20, topTrailing: 20)).fill(.black))
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        p.contentView = host
        let buttonFrame = buttonWindow.convertToScreen(button.frame)
        p.setFrameTopLeftPoint(NSPoint(x: buttonFrame.midX - size.width / 2, y: buttonFrame.minY - 6))
        p.orderFrontRegardless()
        panel = p
        store.panelOpened()
    }

    // MARK: - expand / collapse

    private func expand() {
        guard panel != nil else { return }
        if !panelState.expanded {
            panelState.expanded = true
            panel?.ignoresMouseEvents = false
            panel?.makeKey()
            store.panelOpened()
        }
    }

    private func collapse() {
        guard panelState.expanded else { return }
        panelState.expanded = false
        panelState.page = .main
        if statusItem == nil {
            panel?.ignoresMouseEvents = true
            panel?.resignKey()
        } else {
            panel?.orderOut(nil)
            panel = nil
        }
    }

    // MARK: - event monitors

    private func installMonitors() {
        // Other apps' events: the only way to see clicks on the notch while we ignore mouse
        // events, and clicks anywhere else while expanded.
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let loc = NSEvent.mouseLocation
            Task { @MainActor in
                guard let self else { return }
                if self.panelState.expanded {
                    self.collapse()
                } else if self.panel != nil, self.statusItem == nil, notchHit(loc, notch: self.notchScreenRect) {
                    self.expand()
                }
            }
        } ?? self)
        // Our own events don't reach global monitors.
        // Local monitors fire on the main thread.
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            // Local monitors fire on the main thread.
            guard let self, let panel = self.panel else { return event }
            if event.window === panel {
                if self.panelState.expanded {
                    let pt = event.locationInWindow
                    if self.statusItem == nil {
                        let winH = panel.frame.height
                        let notchH = self.notchScreenRect.height
                        // The visible black shape: centered, 420 wide, top-aligned.
                        let shapeH = min(self.panelState.shapeFrame.height, winH)
                        let shapeW = min(max(self.panelState.shapeFrame.width, 0), 420)
                        let shape = CGRect(x: (panel.frame.width - shapeW) / 2,
                                           y: winH - shapeH, width: shapeW, height: shapeH)
                        if panelClickOutsideShape(pt: pt, shape: shape,
                                                  windowHeight: winH, notchHeight: notchH) {
                            self.collapse()
                        }
                    }
                }
            }
            // Clicks in our other windows (the Add-account popover, NSOpenPanel) must not
            // collapse the panel: collapsing on mouseDown kills the click before its button
            // sees mouseUp. Clicks in other apps are handled by the global monitor.
            return event
        } ?? self)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, self?.panelState.expanded == true {
                if self?.store.drag != nil {
                    self?.store.cancelDrag()
                } else if self?.panelState.page == .settings {
                    self?.panelState.page = .main   // first Esc backs out of Settings
                } else {
                    self?.collapse()
                }
                return nil
            }
            return event
        } ?? self)
        // Hover grows the collapsed notch slightly.
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            let loc = NSEvent.mouseLocation
            Task { @MainActor in
                guard let self, self.panel != nil, self.statusItem == nil else { return }
                self.panelState.hovered = !self.panelState.expanded && notchHit(loc, notch: self.notchScreenRect)
            }
        } ?? self)
    }

    func applicationWillTerminate(_: Notification) {
        for m in monitors { NSEvent.removeMonitor(m) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }
}
