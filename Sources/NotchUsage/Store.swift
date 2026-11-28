import Foundation
import SwiftUI

/// Which provider implementations exist. Keyed by Provider.kind.
func defaultProviders(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String: Provider] {
    let all: [Provider] = [
        ClaudeProvider(home: home),
        CodexProvider(home: home),
        CursorProvider(),
        DevinProvider(),
        NousProvider(),
        AntigravityProvider(home: home),
        KreaProvider(),
    ]
    return all.reduce(into: [:]) { $0[$1.kind] = $1 }
}

/// Provider display order: Claude seats first, then the others.
let providerRank = ["claude": 0, "codex": 1, "cursor": 2, "devin": 3, "nous": 4, "gemini": 5, "krea": 6]

func withTimeout<T: Sendable>(_ seconds: TimeInterval,
                    _ op: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { g in
        g.addTask { try await op() }
        g.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            throw ReadError.failed("timed out")
        }
        let v = try await g.next()!
        g.cancelAll()
        return v
    }
}

/// Holds accounts, last readings, and the refresh machinery. The 10-minute tick,
/// the launch/open staleness checks and the refresh button all funnel here.
@MainActor
final class Store: ObservableObject {
    @Published private(set) var accounts: [Account] = [] { didSet { recomputeRows() } }
    @Published private(set) var dismissed: [String] = []
    @Published var records: [UUID: ReadingRecord] = [:] { didSet { recomputeRows() } }
    @Published private(set) var rows: [UsageRow] = []
    /// Drafts that matched a dismissed key, surfaced by "Show dismissed".
    @Published private(set) var dismissedDrafts: [AccountDraft] = []
    @Published private(set) var refreshing = false
    /// Whether the refresh spinner is on screen — gated so sub-0.3 s refreshes
    /// never flash it and a shown spinner lives at least 0.5 s.
    @Published private(set) var showSpinner = false
    @Published private(set) var loaded = false
    /// --data-dir: show a saved snapshot as-is — no provider reads, no writes.
    var readOnly = false
    /// Row ids expanded for details this session (not persisted).
    @Published var expandedRows: Set<String> = []
    /// Collapsed provider groups and one-line rows (persisted in accounts.json).
    @Published var collapsedProviders: Set<String> = []
    @Published var oneLineAccounts: Set<UUID> = []
    /// Active hold-to-reorder drag (session-only; nil normally).
    @Published var drag: RowDrag? = nil
    /// Set while a drag is/was held so the release never reads as a click.
    @Published var clickSuppressed = false
    /// Row/group frames in the "rows" coordinate space (from a preference key);
    /// drive the drag slot math. Viewport = the scroll view's visible band.
    var rowFrames: [String: CGRect] = [:]
    /// The scroll view's visible band in the same space (edge auto-scroll).
    var rowsViewport: CGRect = .zero
    var scrollProxy: ScrollViewProxy? = nil

    func toggleRowDetails(_ id: String) {
        if expandedRows.contains(id) { expandedRows.remove(id) }
        else { expandedRows.insert(id) }
    }

    let persistence: AccountsStore
    let providers: [String: Provider]

    private var timer: Timer?
    private var lastClaudeRead: [UUID: Date] = [:]
    private var spinnerTask: Task<Void, Never>?

    private func recomputeRows() {
        rows = buildRows(accounts: accounts, records: records)
    }

    var newestReadAt: Date? {
        records.values.compactMap { $0.error == nil ? $0.readAt : nil }.max()
    }

    var checkedAgoText: String {
        guard let t = newestReadAt else { return "no data" }
        let mins = Int(-t.timeIntervalSince(nowProvider()) / 60)
        if mins < 1 { return "just now" }
        if mins < 120 { return "read \(mins) min ago" }
        return "read \(mins / 60) h ago"
    }

    init(persistence: AccountsStore = AccountsStore(),
         providers: [String: Provider]? = nil) {
        self.persistence = persistence
        self.providers = providers ?? defaultProviders()
        let f = persistence.loadAccounts()
        accounts = f.accounts
        dismissed = f.dismissed
        collapsedProviders = Set(f.ui?.collapsedProviders ?? [])
        oneLineAccounts = Set((f.ui?.oneLineAccounts ?? []).compactMap(UUID.init(uuidString:)))
        let rf = persistence.loadReadings()
        records = rf.records.reduce(into: [:]) { out, kv in
            if let id = UUID(uuidString: kv.key) { out[id] = kv.value }
        }
        let priorSchema = f.schemaVersion
        loaded = true
        migrateAccounts(from: priorSchema)
        if accounts.isEmpty && !readOnly {
            Task { await scan() }
        }
    }

    /// One-time cleanup for accounts written by an older version: strip the
    /// generated " (<raw-type>)" label suffix, backfill plan captions, hide
    /// unsubscribed seats. A suffix counts as generated only when the token is
    /// "none" or contains an underscore, so "Work (old)" stays untouched.
    private func migrateAccounts(from priorSchema: Int) {
        var changed = false
        for i in accounts.indices {
            var a = accounts[i]
            if let match = a.label.range(of: " \\(([a-z0-9]+(_[a-z0-9]+)+|none)\\)$",
                                         options: .regularExpression) {
                a.label = String(a.label[a.label.startIndex..<match.lowerBound])
                changed = true
            }
            if let plan = providers[a.provider]?.accountPlan(a), a.plan != plan {
                a.plan = plan
                if plan == "no subscription" { a.hidden = true }
                changed = true
            }
            accounts[i] = a
        }
        if priorSchema < 1 {
            // One-time reorder into provider groups (claude seats by label).
            let rank = { providerRank[$0] ?? providerRank.count }
            accounts.sort {
                rank($0.provider) != rank($1.provider)
                    ? rank($0.provider) < rank($1.provider)
                    : ($0.provider == "claude" ? $0.label < $1.label : $0.order < $1.order)
            }
            for i in accounts.indices { accounts[i].order = i }
            changed = true
        }
        var f = persistence.loadAccounts()
        if changed || f.schemaVersion < 1 {
            f.accounts = accounts
            f.dismissed = dismissed
            f.schemaVersion = max(f.schemaVersion, 1)
            persistence.saveAccounts(f)
        }
    }

    /// Test seam: append an account without a scan.
    func inject(_ account: Account) {
        accounts.append(account)
    }

    /// Test seam: set a record directly.
    func injectRecord(_ id: UUID, _ rec: ReadingRecord) {
        records[id] = rec
    }

    // MARK: - persistence

    private func saveAccounts() {
        guard !readOnly else { return }
        persistence.saveAccounts(AccountsFile(schemaVersion: 1, accounts: accounts,
                                              dismissed: dismissed, ui: uiPrefs))
    }

    private var uiPrefs: UIPrefs {
        UIPrefs(collapsedProviders: collapsedProviders.sorted(),
                oneLineAccounts: oneLineAccounts.map(\.uuidString).sorted())
    }

    // MARK: - collapse / one-line view state

    func providerDisplayName(_ kind: String) -> String {
        providers[kind]?.displayName ?? kind.capitalized
    }

    func setProviderCollapsed(_ kind: String, _ collapsed: Bool) {
        if collapsed { collapsedProviders.insert(kind) }
        else { collapsedProviders.remove(kind) }
        saveAccounts()
    }

    func toggleProviderCollapse(_ kind: String) {
        setProviderCollapsed(kind, !collapsedProviders.contains(kind))
    }

    /// "Collapse all" / "Expand all" from the Usage title's context menu.
    func setAllProvidersCollapsed(_ collapsed: Bool) {
        collapsedProviders = collapsed
            ? Set(rowGroups(rows).filter(\.collapsible).map(\.kind))
            : []
        saveAccounts()
    }

    func setOneLine(_ accountID: UUID, _ on: Bool) {
        if on { oneLineAccounts.insert(accountID) }
        else { oneLineAccounts.remove(accountID) }
        saveAccounts()
    }

    // MARK: - hold-to-reorder drag

    /// Near the scroll view's edges while dragging, scroll the list.
    func autoScrollRows(pointerY: CGFloat) {
        guard let proxy = scrollProxy, !rowsViewport.isEmpty else { return }
        if pointerY < rowsViewport.minY + 24, let first = rowGroups(rows).first {
            proxy.scrollTo("group:\(first.kind)", anchor: .top)
        } else if pointerY > rowsViewport.maxY - 24, let last = rowGroups(rows).last {
            proxy.scrollTo("group:\(last.kind)", anchor: .bottom)
        }
    }

    /// Persist a completed row drag through the shared `order` field.
    func moveRowToSlot(key: String, kind: String, toIndexInGroup: Int) {
        guard let id = UUID(uuidString: key),
              let next = moveRow(accounts, id: id, toIndexInGroup: toIndexInGroup)
        else { return }
        accounts = next
        saveAccounts()
    }

    /// Persist a completed group drag.
    func moveGroupToSlot(_ kind: String, toGroupIndex: Int) {
        accounts = moveGroup(accounts, kind: kind, toGroupIndex: toGroupIndex)
        saveAccounts()
    }

    /// Esc mid-drag: spring the item back and save nothing.
    func cancelDrag() {
        guard var d = drag else { return }
        d.cancelled = true
        d.settling = true
        drag = d
        withAnimation(.spring(response: 0.2, dampingFraction: 1.0)) {
            drag?.offset = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            self?.drag = nil
            NSCursor.pop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.clickSuppressed = false
            }
        }
    }

    private func saveReadings() {
        guard !readOnly else { return }
        var rf = ReadingsFile()
        for (id, rec) in records { rf.records[id.uuidString] = rec }
        persistence.saveReadings(rf)
    }

    // MARK: - refresh

    /// One full pass: every account read concurrently, each with its own timeout
    /// and error. Claude logins are capped at one read per 5 minutes — the
    /// endpoint allows ~1 req/min per login and other tools poll it too.
    /// Polls the spinner gate while a refresh runs, then until the hold rule
    /// lets it hide. Uptime is a monotonic clock for the gate's `now`.
    private func startSpinnerGate() {
        spinnerTask?.cancel()
        spinnerTask = Task { @MainActor [weak self] in
            var gate = SpinnerGate()
            while let self, !Task.isCancelled {
                gate.update(refreshing: self.refreshing,
                            now: ProcessInfo.processInfo.systemUptime)
                self.showSpinner = gate.visible
                if !gate.visible, !self.refreshing { break }
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
            self?.showSpinner = false
        }
    }

    func refresh() async {
        guard !refreshing, !readOnly else { return }
        refreshing = true
        startSpinnerGate()
        defer { refreshing = false }
        let snapshot = accounts
        var results: [UUID: ReadingRecord] = [:]
        await withTaskGroup(of: (UUID, ReadingRecord).self) { group in
            for account in snapshot {
                guard let provider = providers[account.provider] else { continue }
                if account.provider == "claude",
                   let last = lastClaudeRead[account.id],
                   Date().timeIntervalSince(last) < 300 {
                    continue
                }
                if account.provider == "claude" { lastClaudeRead[account.id] = Date() }
                group.addTask {
                    (account.id, await Self.readAccount(provider, account: account))
                }
            }
            for await (id, rec) in group { results[id] = rec }
        }
        // Numbers roll and bars move only when the underlying data changes.
        withAnimation(.easeOut(duration: 0.2)) {
            for (id, rec) in results {
                if rec.reading != nil,
                   let i = accounts.firstIndex(where: { $0.id == id }),
                   let plan = providers[accounts[i].provider]?.accountPlan(accounts[i]),
                   accounts[i].plan != plan {
                    accounts[i].plan = plan
                }
                if rec.reading != nil {
                    records[id] = rec
                } else {
                    // failed read: keep the last good value, mark it with the error
                    records[id] = ReadingRecord(reading: records[id]?.reading,
                                                readAt: records[id]?.readAt,
                                                error: rec.error)
                }
            }
        }
        saveReadings()
    }

    private static func readAccount(_ provider: Provider, account: Account) async -> ReadingRecord {
        do {
            let r = try await withTimeout(60) { try await provider.read(account: account) }
            return ReadingRecord(reading: r, readAt: Date(), error: nil)
        } catch let e as ReadError {
            return ReadingRecord(error: e.errorDescription ?? "read failed")
        } catch {
            return ReadingRecord(error: error.localizedDescription)
        }
    }

    // MARK: - triggers (same shape as before: launch, timer, open, button)

    func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                if self?.newestReadAt.map({ -$0.timeIntervalSinceNow > 600 }) ?? true {
                    await self?.refresh()
                }
            }
        }
    }

    /// Launch: refresh when nothing was read in the last 5 minutes.
    func launchTick() {
        if newestReadAt.map({ -$0.timeIntervalSinceNow > 300 }) ?? true {
            Task { await refresh() }
        }
    }

    /// Panel opens: refresh when nothing was read in the last 3 minutes.
    func panelOpened() {
        if newestReadAt.map({ -$0.timeIntervalSinceNow > 180 }) ?? true {
            Task { await refresh() }
        }
    }

    // MARK: - account management

    /// Detect on every provider; add anything new, skip dismissed keys, and
    /// remember dismissed drafts for "Show dismissed".
    func scan() async {
        guard !readOnly else { return }
        var found: [AccountDraft] = []
        for provider in providers.values {
            if let drafts = try? await provider.detect() { found += drafts }
        }
        apply(drafts: found)
    }

    /// Detect for a single provider (the "Add account" menu). Returns how many
    /// *new* accounts were added; 0 lets the UI show "sign in first".
    @discardableResult
    func detectProvider(_ kind: String) async -> Int {
        guard let provider = providers[kind],
              let drafts = try? await provider.detect() else { return 0 }
        let before = accounts.count
        apply(drafts: drafts)
        return accounts.count - before
    }

    private func apply(drafts: [AccountDraft]) {
        let existing = Set(accounts.map(\.detectionKey))
        // Claude first (seats sorted by their labels), then the rest by rank.
        let rank = { providerRank[$0] ?? providerRank.count }
        let sorted = drafts.sorted {
            rank($0.provider) != rank($1.provider)
                ? rank($0.provider) < rank($1.provider)
                : ($0.provider == "claude" ? $0.label < $1.label : false)
        }
        var list = accounts.sorted { $0.order < $1.order }
        var dismissedFound: [AccountDraft] = []
        for draft in sorted {
            if existing.contains(draft.key) { continue }
            if dismissed.contains(draft.key) {
                dismissedFound.append(draft)
                continue
            }
            let account = Account(provider: draft.provider, label: draft.label,
                                  config: draft.config, plan: draft.plan,
                                  hidden: draft.hidden)
            // New accounts go at the end of their provider's group.
            if let i = list.lastIndex(where: { $0.provider == draft.provider }) {
                list.insert(account, at: i + 1)
            } else {
                list.append(account)
            }
        }
        for i in list.indices { list[i].order = i }
        accounts = list
        dismissedDrafts = dismissedFound
        saveAccounts()
        Task { await refresh() }
    }

    /// A draft the user deleted before, re-added through "Show dismissed".
    func reAdd(_ draft: AccountDraft) {
        dismissed.removeAll { $0 == draft.key }
        dismissedDrafts.removeAll { $0.key == draft.key }
        accounts.append(Account(provider: draft.provider, label: draft.label,
                                config: draft.config, plan: draft.plan,
                                hidden: draft.hidden,
                                order: (accounts.map(\.order).max() ?? -1) + 1))
        saveAccounts()
        Task { await refresh() }
    }

    func rename(_ account: Account, to label: String) {
        guard let i = accounts.firstIndex(where: { $0.id == account.id }),
              !label.isEmpty else { return }
        accounts[i].label = label
        saveAccounts()
    }

    func setHidden(_ account: Account, _ hidden: Bool) {
        guard let i = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[i].hidden = hidden
        saveAccounts()
    }

    /// Removes the account and remembers its detection key so a scan never
    /// re-adds it. Never touches the provider's files or Keychain items.
    func delete(_ account: Account) {
        guard let i = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        let key = accounts[i].detectionKey
        if accounts[i].provider == "krea" {
            // The NotchUsage.krea Keychain item is ours — delete it with the
            // account (unlike other apps' logins, which we never touch).
            kreaDeleteTokens(accountID: accounts[i].id)
        }
        accounts.remove(at: i)
        records.removeValue(forKey: account.id)
        if !dismissed.contains(key) { dismissed.append(key) }
        saveAccounts()
        saveReadings()
    }

    /// The Krea row's optional plan fields (nil clears them).
    func updateKreaConfig(_ account: Account, plan: Int?, renewsDay: Int?) {
        guard let i = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        if let plan, plan > 0 { accounts[i].config["kreaPlan"] = "\(plan)" }
        else { accounts[i].config.removeValue(forKey: "kreaPlan") }
        if let day = renewsDay, (1...31).contains(day) {
            accounts[i].config["kreaRenewsDay"] = "\(day)"
        } else { accounts[i].config.removeValue(forKey: "kreaRenewsDay") }
        saveAccounts()
    }

    /// A user-set renewal always overrides the provider's; clearing falls
    /// back to whatever the provider reports.
    func setRenewal(_ account: Account, date: Date, period: String) {
        guard let i = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[i].renewal = Renewal(date: date, period: period, source: "user")
        saveAccounts()
    }

    func clearRenewal(_ account: Account) {
        guard let i = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[i].renewal = nil
        saveAccounts()
    }

    @Published var kreaSigningIn = false

    /// Add account → Krea: OAuth consent in the browser, loopback catch,
    /// our own Keychain item. Returns an error message on failure.
    func signInKrea() async -> String? {
        guard !kreaSigningIn else { return "Sign-in already running" }
        kreaSigningIn = true
        defer { kreaSigningIn = false }
        do {
            let pending = try await KreaSignIn.prepare()
            NSWorkspace.shared.open(pending.authorizeURL)
            let (account, tokens) = try await KreaSignIn.finish(pending)
            var a = account
            a.order = (accounts.map(\.order).max() ?? -1) + 1
            try kreaSaveTokens(tokens, accountID: a.id)
            accounts.append(a)
            saveAccounts()
            await KreaIcon.fetchAndCache()
            IconCache.shared.reset("krea")
            await refresh()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func move(_ account: Account, direction: Int) {
        var visible = accounts.sorted { $0.order < $1.order }
        guard let i = visible.firstIndex(where: { $0.id == account.id }) else { return }
        let j = i + direction
        guard j >= 0, j < visible.count else { return }
        visible.swapAt(i, j)
        for (idx, var a) in visible.enumerated() {
            a.order = idx
            if let k = accounts.firstIndex(where: { $0.id == a.id }) { accounts[k] = a }
        }
        saveAccounts()
    }

    // MARK: - Claude "add account" flow

    /// Slug for the dir name: "Work 2" -> "work-2" -> ~/.claude-work-2.
    nonisolated static func claudeSlug(_ name: String) -> String {
        name.lowercased()
            .map { $0.isLetter || $0.isNumber ? $0 : "-" }
            .reduce(into: "") { $0.append($1) }
            .split(separator: "-").joined(separator: "-")
    }

    /// The exact command the generated .command file runs. CLAUDE_CONFIG_DIR is
    /// set only for non-default dirs — ~/.claude must never see it.
    nonisolated static func claudeLoginCommand(dir: String, home: String = NSHomeDirectory()) -> String {
        if dir == home + "/.claude" {
            return "claude auth login"
        }
        return "CLAUDE_CONFIG_DIR=\"\(dir)\" claude auth login"
    }

    /// Write a temp .command script that runs the login in Terminal, chmod 700,
    /// open it, then delete it.
    func launchClaudeLogin(dir: String) throws {
        let script = "#!/bin/zsh\n\(Self.claudeLoginCommand(dir: dir))\n"
        let url = FileManager.default.temporaryDirectory
            .appending(path: "notchusage-login-\(UUID().uuidString).command")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        let p = Process()
        p.executableURL = URL(filePath: "/usr/bin/open")
        p.arguments = [url.path]
        try p.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Poll the Keychain item every 3 s for up to 5 min. Injectable checker so
    /// tests never touch the real Keychain.
    func waitForClaudeLogin(dir: String,
                            exists: (String) -> Bool = keychainExists) async -> Bool {
        let svc = claudeKeychainService(configDir: dir)
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            if exists(svc) { return true }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        return false
    }

    /// After the login lands, label the account from .claude.json once it appears.
    func addClaudeAccount(dir: String, provider: ClaudeProvider) async {
        let label = provider.label(forDir: dir)
        accounts.append(Account(provider: "claude", label: label,
                                config: ["dir": dir],
                                order: (accounts.map(\.order).max() ?? -1) + 1))
        saveAccounts()
        await refresh()
    }
}
