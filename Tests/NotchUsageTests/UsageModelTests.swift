import XCTest
@testable import NotchUsage

final class UsageModelTests: XCTestCase {

    // MARK: - provider response parsing (scrubbed fixtures, inline)

    func testClaudeUsageParses() throws {
        let json = """
        {"five_hour":{"utilization":12.4,"resets_at":"2026-11-28T15:00:00Z"},
         "seven_day":{"utilization":3.6,"resets_at":"2026-11-29T07:59:00Z"}}
        """
        let r = try ClaudeProvider.parse(Data(json.utf8))
        XCTAssertEqual(r.windows["5h"]?.used, 12)
        XCTAssertEqual(r.windows["week"]?.used, 4)
        XCTAssertEqual(r.windows["week"]?.resetsAt,
                       isoDate("2026-11-29T07:59:00Z"))
    }

    func testCodexRateLimitsParse() throws {
        let rl: [String: Any] = [
            "planType": "plus",
            "primary": ["usedPercent": 31.6, "windowDurationMins": 300, "resetsAt": 1_764_300_000.0],
            "secondary": ["usedPercent": 2.0, "windowDurationMins": 10_080, "resetsAt": 1_764_900_000.0],
            "credits": ["hasCredits": true, "balance": 1_234.0],
        ]
        let r = CodexProvider.parse(rl)
        XCTAssertEqual(r.windows["5h"]?.used, 32)
        XCTAssertEqual(r.windows["week"]?.used, 2)
        XCTAssertEqual(r.plan, "plus")
        XCTAssertEqual(r.note, "credit balance 1,234")
    }

    func testCursorUsageSummaryParses() throws {
        let json = """
        {"billingCycleStart":"2026-11-01T00:00:00Z","billingCycleEnd":"2026-12-01T00:00:00Z",
         "membershipType":"pro_plus",
         "individualUsage":{"plan":{"used":0,"limit":7000,"remaining":7000,
         "autoPercentUsed":0,"apiPercentUsed":0,"totalPercentUsed":0}}}
        """
        let r = try CursorProvider.parse(Data(json.utf8))
        XCTAssertEqual(r.plan, "Pro+")
        XCTAssertEqual(r.windows["month"]?.used, 0)
        XCTAssertEqual(r.windows["month"]?.resetsAt,
                       isoDate("2026-12-01T00:00:00Z"))
        XCTAssertEqual(r.note, "auto 0% · api 0% · 0 of 7000 requests")
    }

    func testDevinStatusParsesWithStringEpochs() throws {
        // The reset fields arrive as decimal strings, not numbers.
        let json = """
        {"userStatus":{"planStatus":{"weeklyQuotaRemainingPercent":56,
         "weeklyQuotaResetAtUnix":"1764900000","dailyQuotaRemainingPercent":88,
         "dailyQuotaResetAtUnix":"1764400000"}},
         "planInfo":{"hideDailyQuota":true,"teamsTier":"TEAMS_TIER_DEVIN_MAX"}}
        """
        let r = try DevinProvider.parse(Data(json.utf8))
        XCTAssertEqual(r.plan, "Devin Max")
        XCTAssertEqual(r.windows["week"]?.used, 44)
        XCTAssertEqual(r.windows["week"]?.resetsAt, Date(timeIntervalSince1970: 1_764_900_000))
        XCTAssertNil(r.windows["day"])  // hideDailyQuota
    }

    func testNousGaugesParse() throws {
        let json = """
        {"gauges":[{"id":"day","label":"Daily","used_bp":0,"resets_at_ms":1764300000000},
                   {"id":"week","label":"Weekly","used_bp":1200,"resets_at_ms":1764900000000},
                   {"id":"month","label":"Monthly","used_bp":2600,"resets_at_ms":1767200000000}],
         "paused_reason":null}
        """
        let r = try NousProvider.parseHermes(Data(json.utf8))
        XCTAssertEqual(r.windows["day"]?.used, 0)
        XCTAssertEqual(r.windows["week"]?.used, 12)
        XCTAssertEqual(r.windows["month"]?.used, 26)
        XCTAssertEqual(r.windows["week"]?.resetsAt, Date(timeIntervalSince1970: 1_764_900_000))
    }

    func testAgyQuotaParsesIncludingDisabled() throws {
        let text = """
        Gemini Models\tFive Hour\tdisabled\t—
        Gemini Models\tWeekly\t12.0%\t2026-11-30T00:00:00Z
        Another pool\tWeekly\t55.0%\t2026-11-30T00:00:00Z
        """
        let r = try AntigravityProvider.parse(text)
        let gem = try XCTUnwrap(r.groups?["Gemini Models"])
        XCTAssertEqual(gem["5h"]?.status, "disabled")
        XCTAssertNil(gem["5h"]?.used)
        XCTAssertEqual(gem["week"]?.used, 88)
        XCTAssertEqual(r.groups?["Another pool"]?["week"]?.used, 45)
    }

    // MARK: - keychain service naming

    func testClaudeKeychainServiceNames() {
        // sha256("/Users/test/.claude-work")[:8] = 03abf0ee
        XCTAssertEqual(claudeKeychainService(configDir: "/Users/test/.claude-work"),
                       "Claude Code-credentials-03abf0ee")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(claudeKeychainService(configDir: home + "/.claude"),
                       "Claude Code-credentials")
    }

    // MARK: - claude detection

    func testClaudeDetectionFindsDirsWithItems() async throws {
        let home = NSTemporaryDirectory() + "nu-home-\(UUID().uuidString)"
        let fm = FileManager.default
        try fm.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/.claude-work", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/.claude-profiles/profile-a", withIntermediateDirectories: true)
        let allowed: Set<String> = [
            "Claude Code-credentials",
            claudeKeychainService(configDir: home + "/.claude-profiles/profile-a"),
        ]
        let p = ClaudeProvider(itemExists: { allowed.contains($0) }, home: home)
        let drafts = try await p.detect()
        XCTAssertEqual(Set(drafts.map { $0.config["dir"]! }),
                       [home + "/.claude", home + "/.claude-profiles/profile-a"])
        // .claude-work has no Keychain item -> skipped
        try? fm.removeItem(atPath: home)
    }

    // MARK: - account store + scan/dismissed

    func testAccountsStoreRoundTrip() throws {
        let dir = URL(filePath: NSTemporaryDirectory() + "nu-store-\(UUID().uuidString)")
        let persistence = AccountsStore(dir: dir)
        let account = Account(provider: "claude", label: "test",
                              config: ["dir": "/tmp/.claude-x"], hidden: true, order: 3)
        persistence.saveAccounts(AccountsFile(accounts: [account], dismissed: ["k1", "k2"]))
        let loaded = persistence.loadAccounts()
        XCTAssertEqual(loaded.accounts, [account])
        XCTAssertEqual(loaded.dismissed, ["k1", "k2"])
        try? FileManager.default.removeItem(at: dir)
    }

    @MainActor
    func testDeleteThenScanNeverReAdds() async {
        let dir = URL(filePath: NSTemporaryDirectory() + "nu-store-\(UUID().uuidString)")
        let draft = AccountDraft(provider: "mock", label: "mock one",
                                 config: ["dir": "/tmp/m"], key: makeDetectionKey(provider: "mock", config: ["dir": "/tmp/m"]))
        let store = Store(persistence: AccountsStore(dir: dir),
                          providers: ["mock": MockProvider(drafts: [draft])])
        await store.scan()
        XCTAssertEqual(store.accounts.count, 1)
        store.delete(store.accounts[0])
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertEqual(store.dismissed, [draft.key])
        await store.scan()
        XCTAssertTrue(store.accounts.isEmpty)              // dismissed wins
        XCTAssertEqual(store.dismissedDrafts.map(\.key), [draft.key])
        store.reAdd(store.dismissedDrafts[0])
        XCTAssertEqual(store.accounts.count, 1)            // explicit re-add works
        XCTAssertTrue(store.dismissed.isEmpty)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - rows + icons

    func testBuildRowsFromAccounts() {
        let a = Account(provider: "nous", label: "Nous Portal", order: 0)
        let b = Account(provider: "gemini", label: "Antigravity", order: 1)
        let c = Account(provider: "claude", label: "hidden seat", hidden: true, order: 2)
        let nous = Reading(windows: ["day": ReadingWindow(used: 0),
                                     "week": ReadingWindow(used: 12),
                                     "month": ReadingWindow(used: 26)])
        let agy = Reading(groups: ["Gemini Models": ["week": ReadingWindow(used: 88),
                                                    "5h": ReadingWindow(status: "disabled")]])
        let rows = buildRows(accounts: [a, b, c], records: [
            a.id: ReadingRecord(reading: nous, readAt: Date()),
            b.id: ReadingRecord(reading: agy, readAt: Date()),
        ])
        XCTAssertEqual(rows.count, 2)  // hidden account skipped; agy one row per group
        XCTAssertEqual(rows[0].binding?.label, "month")
        XCTAssertEqual(rows[0].binding?.window.left, 74)
        XCTAssertEqual(rows[1].title, "Antigravity: Gemini Models")
        XCTAssertEqual(rows[1].windows.first { $0.label == "5h" }?.window.status, "disabled")
    }

    func testFailedReadKeepsStaleReading() {
        let a = Account(provider: "claude", label: "seat", order: 0)
        let good = Reading(windows: ["week": ReadingWindow(used: 2)])
        let stale = ReadingRecord(reading: good, readAt: Date().addingTimeInterval(-3_600),
                                  error: "claude: HTTP 401")
        let rows = buildRows(accounts: [a], records: [a.id: stale])
        XCTAssertFalse(rows[0].ok)
        XCTAssertEqual(rows[0].staleTag, "stale")
        XCTAssertEqual(rows[0].binding?.window.left, 98)
    }

    func testProviderMappingCoversEveryKind() {
        for kind in ["claude", "codex", "cursor", "devin", "nous", "gemini"] {
            XCTAssertNotNil(providerBundleIDs[kind], "no icon mapping for \(kind)")
        }
        XCTAssertNil(providerBundleIDs["bogus"])  // unknown kind -> fallback circle
    }

    // MARK: - claude add-account flow

    func testClaudeLoginCommandText() {
        let home = NSHomeDirectory()
        XCTAssertEqual(Store.claudeLoginCommand(dir: home + "/.claude", home: home),
                       "claude auth login")
        XCTAssertEqual(Store.claudeLoginCommand(dir: "/tmp/.claude-work", home: home),
                       "CLAUDE_CONFIG_DIR=\"/tmp/.claude-work\" claude auth login")
    }

    func testClaudeSlug() {
        XCTAssertEqual(Store.claudeSlug("Work 2"), "work-2")
        XCTAssertEqual(Store.claudeSlug("my seat!"), "my-seat")
    }

    @MainActor
    func testWaitForClaudeLoginPollsChecker() async {
        let dir = URL(filePath: NSTemporaryDirectory() + "nu-store-\(UUID().uuidString)")
        let store = Store(persistence: AccountsStore(dir: dir), providers: [:])
        var calls = 0
        let ok = await store.waitForClaudeLogin(dir: "/tmp/x") { _ in
            calls += 1
            return calls >= 2
        }
        XCTAssertTrue(ok)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - plan captions

    func testPlanCaptionMapping() {
        let p = ClaudeProvider()
        XCTAssertEqual(p.planCaption(["organizationType": "claude_team"]), "Team")
        XCTAssertEqual(p.planCaption(["organizationType": "claude_enterprise"]), "Enterprise")
        XCTAssertEqual(p.planCaption(["organizationType": "claude_pro"]), "Pro")
        XCTAssertEqual(p.planCaption(["organizationType": "claude_max"]), "Max")
        XCTAssertEqual(p.planCaption(["organizationType": "claude_max",
                                      "userRateLimitTier": "default_claude_max_5x"]), "Max 5x")
        XCTAssertEqual(p.planCaption(["organizationType": "claude_max",
                                      "organizationRateLimitTier": "default_claude_max_20x"]), "Max 20x")
        XCTAssertNil(p.planCaption(["organizationType": "free"]))
        XCTAssertEqual(p.planCaption(["organizationType": "claude_max",
                                      "billingType": "none"]), "no subscription")
        XCTAssertNil(p.planCaption(nil))
    }

    func testDuplicateLabelsGetDirCaption() {
        let a = Account(provider: "claude", label: "same@x", config: ["dir": "/h/.claude"],
                        plan: "Team", order: 0)
        let b = Account(provider: "claude", label: "same@x", config: ["dir": "/h/.claude-x"],
                        plan: "no subscription", hidden: true, order: 1)
        let c = Account(provider: "claude", label: "other@x", config: ["dir": "/h/.claude-y"],
                        plan: "Pro", order: 2)
        XCTAssertEqual(accountCaption(a, among: [a, b, c]), "Team · .claude")
        XCTAssertEqual(accountCaption(b, among: [a, b, c]), "no subscription · .claude-x")
        XCTAssertEqual(accountCaption(c, among: [a, b, c]), "Pro")
        XCTAssertNil(accountCaption(
            Account(provider: "claude", label: "lone@x", config: ["dir": "/h/.claude-z"], order: 3),
            among: [a, b, c]))
    }

    func testUnsubscribedDetectionIsHidden() async throws {
        let home = NSTemporaryDirectory() + "nu-home-\(UUID().uuidString)"
        let fm = FileManager.default
        try fm.createDirectory(atPath: home + "/.claude-extra", withIntermediateDirectories: true)
        let json = #"{"oauthAccount":{"emailAddress":"u@x","billingType":"none","organizationType":"claude_max"}}"#
        try json.write(toFile: home + "/.claude-extra/.claude.json", atomically: true, encoding: .utf8)
        let svc = claudeKeychainService(configDir: home + "/.claude-extra", home: home)
        let p = ClaudeProvider(itemExists: { $0 == svc }, home: home)
        let drafts = try await p.detect()
        XCTAssertEqual(drafts.count, 1)
        XCTAssertTrue(drafts[0].hidden)
        XCTAssertEqual(drafts[0].plan, "no subscription")
        XCTAssertEqual(drafts[0].label, "u@x")
        try? fm.removeItem(atPath: home)
    }

    @MainActor
    func testLabelMigrationStripsGeneratedSuffixOnly() {
        let dir = URL(filePath: NSTemporaryDirectory() + "nu-store-\(UUID().uuidString)")
        let persistence = AccountsStore(dir: dir)
        let keep = Account(provider: "mock", label: "Work (old)", order: 0)
        let stripType = Account(provider: "mock", label: "a@x (stripe_subscription)", order: 1)
        let stripNone = Account(provider: "mock", label: "b@x (none)", order: 2)
        persistence.saveAccounts(AccountsFile(accounts: [keep, stripType, stripNone]))
        let store = Store(persistence: persistence, providers: [:])
        XCTAssertEqual(store.accounts.map(\.label), ["Work (old)", "a@x", "b@x"])
        try? FileManager.default.removeItem(at: dir)
    }

    @MainActor
    func testDetectionOrderingGroupsByProvider() async {
        let dir = URL(filePath: NSTemporaryDirectory() + "nu-store-\(UUID().uuidString)")
        func draft(_ provider: String, _ label: String) -> AccountDraft {
            AccountDraft(provider: provider, label: label,
                         config: ["dir": "/tmp/\(label)"],
                         key: makeDetectionKey(provider: provider, config: ["dir": "/tmp/\(label)"]))
        }
        let claude = MockProvider(drafts: [draft("claude", "b@x"), draft("claude", "a@x")])
        let devin = MockProvider(drafts: [draft("devin", "Devin")])
        // Deliberately unordered provider dict.
        let store = Store(persistence: AccountsStore(dir: dir),
                          providers: ["devin": devin, "claude": claude])
        await store.scan()
        XCTAssertEqual(store.accounts.map(\.label), ["a@x", "b@x", "Devin"])
        // A second scan's new Claude goes to the end of the claude group.
        // A second scan's new Claude goes to the end of the claude group.
        claude.drafts = [draft("claude", "z@x")]
        await store.scan()
        XCTAssertEqual(store.accounts.map(\.label), ["a@x", "b@x", "z@x", "Devin"])
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - geometry (unchanged)

    func testNotchHitIncludesTheScreenTopEdge() {
        let notch = CGRect(x: 663.5, y: 950, width: 185, height: 32)
        XCTAssertTrue(notchHit(CGPoint(x: 756, y: 982), notch: notch))
        XCTAssertTrue(notchHit(CGPoint(x: 663.5, y: 981.5), notch: notch))
        XCTAssertTrue(notchHit(CGPoint(x: 848.5, y: 950), notch: notch))
        XCTAssertFalse(notchHit(CGPoint(x: 756, y: 949), notch: notch))
        XCTAssertFalse(notchHit(CGPoint(x: 660, y: 982), notch: notch))
        XCTAssertFalse(notchHit(CGPoint(x: 756, y: 982), notch: .zero))
    }

    // MARK: - UI pass: domain trim, error copy, fast tag

    func testDomainTrimmingOnlyWhenShared() {
        let visible = [
            Account(provider: "claude", label: "jane@work.com"),
            Account(provider: "claude", label: "rob@work.com"),
            Account(provider: "claude", label: "lone@other.net"),
            Account(provider: "claude", label: "Work Laptop"),   // user label, not an email
        ]
        XCTAssertEqual(displayTitle("jane@work.com", among: visible), "jane")
        XCTAssertEqual(displayTitle("rob@work.com", among: visible), "rob")
        XCTAssertEqual(displayTitle("lone@other.net", among: visible), "lone@other.net")
        XCTAssertEqual(displayTitle("Work Laptop", among: visible), "Work Laptop")
        // tooltip carries the full email for a trimmed title
        let rows = buildRows(accounts: visible, records: [:])
        XCTAssertEqual(rows.first(where: { $0.title == "jane" })?.tooltip, "jane@work.com")
    }

    func testErrorCopyMapping() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let stale = now.addingTimeInterval(-7_200)
        XCTAssertEqual(friendlyError("rate limited", provider: "claude",
                                     readAt: stale, now: now),
                       "Rate limited by Anthropic · retry in 5 min · last read 2h ago")
        XCTAssertEqual(friendlyError("rate limited", provider: "claude",
                                     readAt: nil, now: now),
                       "Rate limited by Anthropic · retry in 5 min · never read")
        XCTAssertEqual(friendlyError("Sign-in expired: run Claude Code on this account to refresh it",
                                     provider: "claude", readAt: nil, now: now),
                       "Sign-in expired · run Claude Code on this account")
        XCTAssertEqual(friendlyError("HTTP 500", provider: "claude", readAt: nil, now: now),
                       "HTTP 500")
    }

    func testFastTagDecision() {
        // The "fast" tag shows exactly when aheadOfPace is true.
        let now = Date(timeIntervalSince1970: 1_000_000)
        var w = ReadingWindow(used: 80, resetsAt: now.addingTimeInterval(9000),
                              length: 18000)
        XCTAssertTrue(w.aheadOfPace(now: now))
        w.used = 50
        XCTAssertFalse(w.aheadOfPace(now: now))
        w.length = nil
        XCTAssertFalse(w.aheadOfPace(now: now))
        // An exhausted window is out, not fast.
        let out = ReadingWindow(used: 100, resetsAt: now.addingTimeInterval(9000),
                                length: 18000)
        XCTAssertFalse(out.aheadOfPace(now: now))
    }

    // MARK: - panel click collapse decision (regression: back-button miss)

    func testPanelClickOutsideShape() {
        let winH: CGFloat = 720, notchH: CGFloat = 32
        let shape = CGRect(x: 70, y: 720 - 500, width: 420, height: 500)
        // The Settings back button sits inside the shape, below the notch strip.
        XCTAssertFalse(panelClickOutsideShape(pt: CGPoint(x: 128, y: 662), shape: shape,
                                              windowHeight: winH, notchHeight: notchH))
        // A mid-slide click position (the button still entering at +420 offset)
        // lands in the transparent strip outside the shape: collapse.
        XCTAssertTrue(panelClickOutsideShape(pt: CGPoint(x: 547, y: 662), shape: shape,
                                             windowHeight: winH, notchHeight: notchH))
        // The top notch strip always collapses even inside the shape.
        XCTAssertTrue(panelClickOutsideShape(pt: CGPoint(x: 128, y: 700), shape: shape,
                                             windowHeight: winH, notchHeight: notchH))
        // Any other in-shape point passes through to the views.
        XCTAssertFalse(panelClickOutsideShape(pt: CGPoint(x: 280, y: 300), shape: shape,
                                              windowHeight: winH, notchHeight: notchH))
    }

    // MARK: - limits array, pace, month length, Claude summary

    func testClaudeLimitsPreferredWithScopedWindows() throws {
        let json = """
        {"five_hour":{"utilization":23.0,"resets_at":"2026-11-28T15:00:00Z"},
         "seven_day":{"utilization":68.0,"resets_at":"2026-11-30T00:00:00Z"},
         "limits":[
           {"kind":"session","group":"session","percent":23,"severity":"normal",
            "resets_at":"2026-11-28T15:00:00Z","scope":null,"is_active":false},
           {"kind":"weekly_all","group":"weekly","percent":68,"is_active":true,
            "resets_at":"2026-11-30T00:00:00Z","scope":null},
           {"kind":"weekly_scoped","group":"weekly","percent":64,"is_active":false,
            "resets_at":"2026-11-29T00:00:00Z","scope":{"model":{"display_name":"Fable"}}}],
         "extra_usage":{"is_enabled":false}}
        """.data(using: .utf8)!
        let r = try ClaudeProvider.parse(json)
        XCTAssertEqual(Set(r.windows.keys), ["5h", "week", "week · Fable"])
        XCTAssertEqual(r.windows["5h"]?.used, 23)
        XCTAssertEqual(r.windows["week"]?.length, 7 * 86400)
        XCTAssertTrue(r.windows["week"]?.isActive == true)
        XCTAssertEqual(r.windows["week · Fable"]?.used, 64)
        XCTAssertEqual(r.windows["week · Fable"]?.length, 7 * 86400)
        let row = UsageRow(id: "x", accountID: UUID(), kind: "claude", title: "t",
                           windows: orderedWindows(r.windows), ok: true)
        // is_active picks the headline window even when another window has less left.
        XCTAssertEqual(row.binding?.label, "week")
    }

    func testClaudeFallsBackToUtilizationKeys() throws {
        let json = """
        {"five_hour":{"utilization":23.0,"resets_at":"2026-11-28T15:00:00Z"},
         "seven_day":{"utilization":68.0,"resets_at":"2026-11-30T00:00:00Z"}}
        """.data(using: .utf8)!
        let r = try ClaudeProvider.parse(json)
        XCTAssertEqual(r.windows["5h"]?.used, 23)
        XCTAssertEqual(r.windows["5h"]?.length, 5 * 3600)
        XCTAssertEqual(r.windows["week"]?.used, 68)
        XCTAssertFalse(r.windows["week"]?.isActive ?? true)
    }

    func testClaudeExtraUsageNote() throws {
        let json = """
        {"seven_day":{"utilization":68.0,"resets_at":"2026-11-30T00:00:00Z"},
         "extra_usage":{"is_enabled":true,"used_credits":4.2,"monthly_limit":20.0,
                        "currency":"USD","decimal_places":2}}
        """.data(using: .utf8)!
        let r = try ClaudeProvider.parse(json)
        XCTAssertEqual(r.note, "extra usage 4.20 of 20.00 USD")
    }

    func testPaceMath() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var w = ReadingWindow(used: 50, resetsAt: now.addingTimeInterval(9000),
                              length: 18000)
        XCTAssertEqual(w.paceRemaining(now: now) ?? -1, 0.5, accuracy: 0.001)
        // 50% left vs 50% time remaining → on pace.
        XCTAssertFalse(w.aheadOfPace(now: now))
        // 20% left vs 50% time remaining → burning fast → ahead of pace.
        w.used = 80
        XCTAssertTrue(w.aheadOfPace(now: now))
        // Past the reset → clamped to 0.
        w.resetsAt = now.addingTimeInterval(-100)
        XCTAssertEqual(w.paceRemaining(now: now) ?? -1, 0)
        // No length → no tick, never ahead.
        let noLen = ReadingWindow(used: 80, resetsAt: now.addingTimeInterval(9000))
        XCTAssertNil(noLen.paceRemaining(now: now))
        XCTAssertFalse(noLen.aheadOfPace(now: now))
    }

    func testCursorMonthLengthFromCycle() throws {
        let json = """
        {"membershipType":"pro",
         "individualUsage":{"plan":{"totalPercentUsed":40.0}},
         "billingCycleStart":"2026-11-01T00:00:00Z",
         "billingCycleEnd":"2026-12-01T00:00:00Z"}
        """.data(using: .utf8)!
        let r = try CursorProvider.parse(json)
        XCTAssertEqual(r.windows["month"]?.length ?? -1, 30 * 86400, accuracy: 1)
    }

    func testClaudeSummary() {
        func seat(_ label: String, hidden: Bool = false) -> Account {
            Account(provider: "claude", label: label, hidden: hidden)
        }
        func rec(_ h5: Double, _ week: Double) -> ReadingRecord {
            ReadingRecord(reading: Reading(windows: [
                "5h": ReadingWindow(used: 100 - h5),
                "week": ReadingWindow(used: 100 - week)]), readAt: Date())
        }
        let a = seat("ann@x.com"), b = seat("bob@x.com"), c = seat("cat@x.com", hidden: true)
        let records: [UUID: ReadingRecord] = [
            a.id: rec(93, 40),     // best 5h; week under 15% left
            b.id: rec(10, 80),     // best week
            // no record for c's counterpart: simulate an errored seat with a 3rd visible seat
        ]
        let d = seat("dan@x.com")
        let accts = [a, b, d, c]
        let recs: [UUID: ReadingRecord] = records.merging([
            d.id: ReadingRecord(reading: nil, readAt: Date(), error: "rate limited")]) { $1 }
        let lines = claudeSummary(accounts: accts, records: recs)
        XCTAssertEqual(lines.count, 2)
        let h5 = lines[0], wk = lines[1]
        XCTAssertEqual(h5.bestLabel, "ann")
        XCTAssertEqual(h5.bestLeft, 93)
        XCTAssertEqual(h5.underThreshold, 1)   // bob at 10% left
        XCTAssertEqual(h5.total, 2)
        XCTAssertEqual(h5.unread, 1)           // dan errored
        XCTAssertEqual(wk.bestLabel, "bob")
        XCTAssertEqual(wk.bestLeft, 80)
        XCTAssertEqual(wk.underThreshold, 0)
    }
    // MARK: - Emil pass: press feedback + spinner gating

    func testPressableReduceMotionDropsScale() {
        // Pressed icon-only and text buttons shrink; under Reduce Motion they don't.
        XCTAssertEqual(pressScale(pressed: true, iconOnly: true, reduceMotion: false), 0.96)
        XCTAssertEqual(pressScale(pressed: true, iconOnly: false, reduceMotion: false), 0.97)
        XCTAssertEqual(pressScale(pressed: true, iconOnly: true, reduceMotion: true), 1)
        XCTAssertEqual(pressScale(pressed: true, iconOnly: false, reduceMotion: true), 1)
        XCTAssertEqual(pressScale(pressed: false, iconOnly: true, reduceMotion: false), 1)
    }

    func testSpinnerGate() {
        // A refresh that ends inside 0.3 s never shows the spinner.
        var g = SpinnerGate()
        g.update(refreshing: true, now: 0)
        g.update(refreshing: true, now: 0.2)
        XCTAssertFalse(g.visible)
        g.update(refreshing: false, now: 0.25)
        XCTAssertFalse(g.visible)

        // Past 0.3 s it appears, then stays at least 0.5 s after that.
        g.update(refreshing: true, now: 1.0)
        g.update(refreshing: true, now: 1.35)
        XCTAssertTrue(g.visible)
        g.update(refreshing: false, now: 1.5)
        XCTAssertTrue(g.visible)   // only 0.15 s shown — held
        g.update(refreshing: false, now: 1.9)
        XCTAssertFalse(g.visible)  // 0.55 s shown — released

        // A long refresh shows it at 0.3 s and it drops as soon as the refresh
        // ends (the 0.5 s hold is already satisfied).
        var g2 = SpinnerGate()
        g2.update(refreshing: true, now: 0)
        g2.update(refreshing: true, now: 0.31)
        XCTAssertTrue(g2.visible)
        g2.update(refreshing: false, now: 2.0)
        XCTAssertFalse(g2.visible)
    }

    // MARK: - provider collapse: groups, summary, ui prefs

    private func groupRow(_ kind: String, _ title: String, ok: Bool,
                          _ windows: [(String, ReadingWindow)]) -> UsageRow {
        UsageRow(id: UUID().uuidString, accountID: UUID(), kind: kind,
                 title: title, plan: nil, caption: nil, note: nil, tooltip: nil,
                 windows: windows.map { (label: $0.0, window: $0.1) },
                 ok: ok, error: ok ? nil : "err", readAt: nil)
    }

    func testProviderSummaryBestSelection() {
        let soon = Date(timeIntervalSince1970: 1_800_000_000)
        let group = ProviderRowGroup(kind: "claude", rows: [
            groupRow("claude", "ann", ok: true, [("week", ReadingWindow(used: 70, resetsAt: soon))]),
            groupRow("claude", "bob", ok: true, [("week", ReadingWindow(used: 5, resetsAt: soon))]),
            // errored seat reports more left but must be skipped
            groupRow("claude", "zed", ok: false, [("week", ReadingWindow(used: 0, resetsAt: soon))]),
        ])
        let s = providerGroupSummary(group)
        XCTAssertEqual(s.count, 3)
        XCTAssertEqual(s.unread, 1)
        XCTAssertEqual(s.bestTitle, "bob")
        XCTAssertEqual(s.bestLeft, 95)
        XCTAssertEqual(s.bestWindowLabel, "week")

        // Ties go to the later reset.
        let later = soon.addingTimeInterval(3600)
        let tied = ProviderRowGroup(kind: "claude", rows: [
            groupRow("claude", "ann", ok: true, [("week", ReadingWindow(used: 50, resetsAt: soon))]),
            groupRow("claude", "bob", ok: true, [("week", ReadingWindow(used: 50, resetsAt: later))]),
        ])
        XCTAssertEqual(providerGroupSummary(tied).bestTitle, "bob")
    }

    func testProviderSummaryCounts() {
        let group = ProviderRowGroup(kind: "claude", rows: [
            groupRow("claude", "low1", ok: true, [("week", ReadingWindow(used: 90))]),   // 10 left
            groupRow("claude", "low2", ok: true, [("week", ReadingWindow(used: 86))]),   // 14 left
            groupRow("claude", "fine", ok: true, [("week", ReadingWindow(used: 50))]),   // 50 left
            groupRow("claude", "out", ok: false, [("week", ReadingWindow(used: 0))]),
        ])
        let s = providerGroupSummary(group)
        XCTAssertEqual(s.low, 2)
        XCTAssertEqual(s.unread, 1)
    }

    func testProviderSummaryClaudeMinisAreBestPerWindow() {
        let group = ProviderRowGroup(kind: "claude", rows: [
            groupRow("claude", "ann", ok: true, [
                ("5h", ReadingWindow(used: 30)), ("week", ReadingWindow(used: 80))]),
            groupRow("claude", "bob", ok: true, [
                ("5h", ReadingWindow(used: 90)), ("week", ReadingWindow(used: 10))]),
        ])
        let s = providerGroupSummary(group)
        XCTAssertEqual(s.minis.count, 2)
        XCTAssertEqual(s.minis[0].label, "5h")
        XCTAssertEqual(s.minis[0].window.left, 70)   // ann's 5h is better
        XCTAssertEqual(s.minis[1].label, "week")
        XCTAssertEqual(s.minis[1].window.left, 90)   // bob's week is better
    }

    func testProviderSummaryAntigravityPools() {
        let group = ProviderRowGroup(kind: "gemini", rows: [
            groupRow("gemini", "pool a", ok: true, [("week", ReadingWindow(used: 10))]),
            groupRow("gemini", "pool b", ok: true, [("week", ReadingWindow(used: 20))]),
        ])
        let s = providerGroupSummary(group)
        XCTAssertEqual(s.minis.count, 2)             // one per pool's binding window
        XCTAssertEqual(s.minis.map(\.label), ["week", "week"])
        XCTAssertEqual(s.bestTitle, "pool a")
    }

    func testUIPrefsRoundTripAndOldFileDefault() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "nu-ui-\(UUID().uuidString)")
        let store = AccountsStore(dir: dir)
        var f = AccountsFile(schemaVersion: 1, accounts: [],
                             ui: UIPrefs(collapsedProviders: ["claude"],
                                         oneLineAccounts: [UUID().uuidString]))
        store.saveAccounts(f)
        let loaded = store.loadAccounts()
        XCTAssertEqual(loaded.ui, f.ui)
        XCTAssertEqual(loaded.schemaVersion, 1)

        // A file written before "ui" existed decodes as nil = all expanded.
        f.ui = nil
        store.saveAccounts(f)
        XCTAssertNil(store.loadAccounts().ui)
        try? FileManager.default.removeItem(at: dir)
    }

    func testSingleVisibleRowGetsNoHeader() {
        // 5 hidden Claude seats + 1 visible -> a one-row group, not collapsible.
        var accounts = (0..<5).map {
            Account(provider: "claude", label: "u\($0)@x.com", hidden: true, order: $0)
        }
        accounts.append(Account(provider: "claude", label: "solo@x.com", order: 5))
        let groups = rowGroups(buildRows(accounts: accounts, records: [:]))
        XCTAssertEqual(groups.count, 1)
        XCTAssertFalse(groups[0].collapsible)

        // Two visible -> collapsible.
        accounts.append(Account(provider: "claude", label: "other@x.com", order: 6))
        let g2 = rowGroups(buildRows(accounts: accounts, records: [:]))
        XCTAssertTrue(g2[0].collapsible)
    }

    // MARK: hold-to-reorder

    private func reorderFixture() -> [Account] {
        [Account(provider: "claude", label: "a", order: 0),
         Account(provider: "claude", label: "b", order: 1),
         Account(provider: "claude", label: "c", order: 2),
         Account(provider: "cursor", label: "cur", order: 3),
         Account(provider: "krea", label: "k", order: 4)]
    }

    func testHoldVsClick() {
        XCTAssertFalse(isDragPress(0.1))
        XCTAssertFalse(isDragPress(0.349))
        XCTAssertTrue(isDragPress(0.35))
        XCTAssertTrue(isDragPress(2.0))
    }

    func testMoveRowWithinGroup() {
        let accs = reorderFixture()
        // a (index 0) -> slot 2 among the others: [b, c, a, cur, k]
        let out = moveRow(accs, id: accs[0].id, toIndexInGroup: 2)!
        XCTAssertEqual(out.map(\.label), ["b", "c", "a", "cur", "k"])
        XCTAssertEqual(out.map(\.order), [0, 1, 2, 3, 4])
        // order persists through the same field Settings uses
        XCTAssertEqual(out.first(where: { $0.label == "a" })?.order, 2)
    }

    func testMoveRowClampsInsideGroup() {
        let accs = reorderFixture()
        // Asking for slot 99 must land inside the claude group, never after
        // the cursor/krea groups.
        let out = moveRow(accs, id: accs[0].id, toIndexInGroup: 99)!
        XCTAssertEqual(out.map(\.label), ["b", "c", "a", "cur", "k"])
    }

    func testMoveRowMissing() {
        XCTAssertNil(moveRow(reorderFixture(), id: UUID(), toIndexInGroup: 0))
    }

    func testMoveGroup() {
        let accs = reorderFixture()
        let out = moveGroup(accs, kind: "claude", toGroupIndex: 2)
        XCTAssertEqual(out.map(\.provider), ["cursor", "krea", "claude", "claude", "claude"])
        XCTAssertEqual(out.map(\.order), [0, 1, 2, 3, 4])
        // group members stay in their internal order
        XCTAssertEqual(out.filter { $0.provider == "claude" }.map(\.label),
                       ["a", "b", "c"])
    }

    func testDragSlotMath() {
        // three 50pt rows, 10pt gap; dragging row 0 down past row 1's center
        // (60) but not row 2's (120) -> slot 1
        let h: [CGFloat] = [50, 50, 50]
        XCTAssertEqual(dragSlot(offset: 0, origin: 0, heights: h, gap: 10), 0)
        XCTAssertEqual(dragSlot(offset: 70, origin: 0, heights: h, gap: 10), 1)
        XCTAssertEqual(dragSlot(offset: 130, origin: 0, heights: h, gap: 10), 2)
        // upward: row 2 dragged above row 0's center
        XCTAssertEqual(dragSlot(offset: -140, origin: 2, heights: h, gap: 10), 0)
    }

    func testItemShiftOpensSlot() {
        // [D,a,b,c]: D dragged to slot 2 -> a,b shift up, c stays
        XCTAssertEqual(itemShift(index: 1, origin: 0, slot: 2, extent: 60), -60)
        XCTAssertEqual(itemShift(index: 2, origin: 0, slot: 2, extent: 60), -60)
        XCTAssertEqual(itemShift(index: 3, origin: 0, slot: 2, extent: 60), 0)
        // dragging up from 3 to slot 0 -> a,b,c shift down
        XCTAssertEqual(itemShift(index: 0, origin: 3, slot: 0, extent: 60), 60)
    }

    func testDropTargetLandsAtSlot() {
        // D(50) at origin 0 -> slot 2: lands after two 50pt rows + 2 gaps.
        XCTAssertEqual(dropTargetOffset(origin: 0, slot: 2,
                                        heights: [50, 50, 50], gap: 10), 120)
        XCTAssertEqual(dropTargetOffset(origin: 0, slot: 0,
                                        heights: [50, 50, 50], gap: 10), 0)
    }

    func testRubberBand() {
        XCTAssertEqual(rubberBanded(10, min: 0, max: 100), 10)
        XCTAssertEqual(rubberBanded(110, min: 0, max: 100), 103)
        XCTAssertEqual(rubberBanded(-10, min: 0, max: 100), -3)
    }


    // MARK: Krea

    func testKreaMetadataParse() {
        let meta = KreaOAuthMetadata.parse(json: [
            "authorization_endpoint": "https://www.krea.ai/auth/v1/oauth/authorize",
            "token_endpoint": "https://www.krea.ai/auth/v1/oauth/token",
            "registration_endpoint": "https://www.krea.ai/auth/v1/oauth/clients/register",
            "userinfo_endpoint": "https://www.krea.ai/auth/v1/oauth/userinfo",
        ])
        XCTAssertEqual(meta?.authorizationEndpoint,
                       "https://www.krea.ai/auth/v1/oauth/authorize")
        XCTAssertEqual(meta?.userinfoEndpoint,
                       "https://www.krea.ai/auth/v1/oauth/userinfo")
        XCTAssertNil(KreaOAuthMetadata.parse(json: ["authorization_endpoint": "x"]))
    }

    /// RFC 7636 appendix B test vector.
    func testPKCEVector() {
        let v = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        XCTAssertEqual(pkceChallenge(verifier: v),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        XCTAssertEqual(pkceVerifier().count, 43)
    }

    func testKreaAuthorizeURLParams() {
        let url = kreaAuthorizeURL(
            endpoint: "https://www.krea.ai/auth/v1/oauth/authorize",
            clientID: "cid", redirectURI: "http://127.0.0.1:9/callback",
            state: "st", challenge: "ch")!
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            .queryItems!.reduce(into: [:]) { $0[$1.name] = $1.value }
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["client_id"], "cid")
        XCTAssertEqual(items["redirect_uri"], "http://127.0.0.1:9/callback")
        XCTAssertEqual(items["state"], "st")
        XCTAssertEqual(items["code_challenge"], "ch")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["scope"], "profile email")
        XCTAssertEqual(items["resource"], "https://api.krea.ai/mcp")
    }

    func testKreaPreflightGuard() {
        let call = KreaMCP.generateCall(id: 1, arguments: [
            "preflight": true, "model": "image/krea/krea-3"])
        let body = try! JSONSerialization.data(withJSONObject: call)
        let text = String(data: body, encoding: .utf8)!
        XCTAssertTrue(text.contains("\"preflight\":true"))
    }

    /// The real get_balance shape (ids scrubbed): structuredContent mirrors
    /// the JSON inside the text content block.
    func testKreaBalanceParse() throws {
        // the real get_balance result (ids scrubbed)
        let result: [String: Any] = [
            "content": [["type": "text",
                         "text": "{\"plan\":{\"name\":\"Individual Max 1\",\"monthly_compute_units\":40000},\"compute_units\":{\"total\":31208.397777777776}}"]],
            "structuredContent": [
                "plan": ["name": "Individual Max 1",
                         "billing_period": "yearly",
                         "monthly_compute_units": 40000],
                "compute_units": ["total": 31208.397777777776]],
        ]
        let b = KreaMCP.balance(result: result)!
        XCTAssertEqual(b.total, 31208.397777777776, accuracy: 0.001)
        XCTAssertEqual(b.planUnits, 40000)
        XCTAssertEqual(b.planName, "Individual Max 1")
        XCTAssertEqual(b.billingPeriod, "yearly")
        // same payload inside an SSE stream, text content only
        let sse = Data(#"""
        event: message
        data: {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"compute_units\":{\"total\":77.5}}"}]}}
        """#.utf8)
        XCTAssertEqual(KreaMCP.balance(result: KreaMCP.rpcResult(data: sse)!)?.total,
                       77.5)
    }

    func testKreaToolErrorIsReadable() {
        let result: [String: Any] = ["isError": true, "content": [[
            "type": "text",
            "text": "MCP error -32602: Tool generate not found"]]]
        XCTAssertEqual(KreaMCP.toolError(result: result),
                       "MCP error -32602: Tool generate not found")
        XCTAssertNil(KreaMCP.toolError(result: ["isError": false]))
    }

    func testKreaReadingMath() {
        let now = Date(timeIntervalSince1970: 1_795_829_897) // Nov 28 2025-ish
        let r = kreaReading(available: 225, planUnits: 450, renewsDay: 1, now: now)
        XCTAssertEqual(r.windows["month"]?.left ?? -1, 50, accuracy: 0.01)
        XCTAssertNotNil(r.windows["month"]?.resetsAt)
        let r2 = kreaReading(available: 1234, planUnits: nil, renewsDay: nil, now: now)
        XCTAssertNil(r2.windows["units"]?.left)
        XCTAssertTrue(r2.windows["units"]?.status?.contains("1,234 CU left") ?? false)
        let r3 = kreaReading(available: 900, planUnits: 450, renewsDay: 1, now: now)
        XCTAssertEqual(r3.windows["month"]?.left, 100)
        XCTAssertTrue(r3.note?.contains("900") ?? false)
    }

    func testKreaNextRenewal() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let now = cal.date(from: DateComponents(year: 2025, month: 11, day: 28))!
        let r = kreaNextRenewal(day: 1, now: now)
        XCTAssertEqual(cal.component(.month, from: r), 12)
        XCTAssertEqual(cal.component(.day, from: r), 1)
        let r2 = kreaNextRenewal(day: 30, now: now)
        XCTAssertEqual(cal.component(.day, from: r2), 30)
        XCTAssertEqual(cal.component(.month, from: r2), 11)
    }

    func testKreaTokenExpiry() {
        let now = Date()
        XCTAssertTrue(tokenNeedsRefresh(expiresAt: now.addingTimeInterval(30), now: now))
        XCTAssertTrue(tokenNeedsRefresh(expiresAt: now.addingTimeInterval(-10), now: now))
        XCTAssertFalse(tokenNeedsRefresh(expiresAt: now.addingTimeInterval(3600), now: now))
    }

    func testNextRenewal() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        func d(_ y: Int, _ m: Int, _ day: Int) -> Date {
            cal.date(from: DateComponents(year: y, month: m, day: day))!
        }
        // Monthly roll, preserving the day across month ends (clamped).
        let jan31 = d(2025, 1, 31)
        let feb = try XCTUnwrap(nextRenewal(date: jan31, period: "monthly",
                                          now: d(2025, 2, 15)))
        XCTAssertEqual(cal.component(.month, from: feb), 2)
        XCTAssertEqual(cal.component(.day, from: feb), 28)
        let febLeap = try XCTUnwrap(nextRenewal(date: d(2024, 1, 31),
                                              period: "monthly", now: d(2024, 2, 15)))
        XCTAssertEqual(cal.component(.day, from: febLeap), 29)
        // Plain monthly roll to the next month.
        let next = try XCTUnwrap(nextRenewal(date: d(2025, 11, 5), period: "monthly",
                                             now: d(2025, 11, 28)))
        XCTAssertEqual(next, d(2025, 12, 5))
        // A future date this month stays put.
        XCTAssertEqual(nextRenewal(date: d(2025, 11, 30), period: "monthly",
                                   now: d(2025, 11, 28)), d(2025, 11, 30))
        // Yearly.
        XCTAssertEqual(nextRenewal(date: d(2025, 3, 10), period: "yearly",
                                   now: d(2026, 1, 1)), d(2026, 3, 10))
        // "once" in the past ends; in the future it keeps its date.
        XCTAssertNil(nextRenewal(date: d(2025, 10, 10), period: "once",
                                 now: d(2025, 11, 28)))
        XCTAssertEqual(nextRenewal(date: d(2026, 1, 1), period: "once",
                                   now: d(2025, 11, 28)), d(2026, 1, 1))
    }

    func testEffectiveRenewalUserBeatsProvider() {
        let p = Renewal(date: Date(timeIntervalSince1970: 100), period: "monthly",
                        source: "provider")
        let u = Renewal(date: Date(timeIntervalSince1970: 200), period: "yearly",
                        source: "user")
        var a = Account(provider: "cursor", label: "x")
        let rec = ReadingRecord(reading: Reading(renewal: p), readAt: Date())
        XCTAssertEqual(effectiveRenewal(account: a, record: rec), p)
        a.renewal = u
        XCTAssertEqual(effectiveRenewal(account: a, record: rec), u)
        // Clearing the user value falls back to the provider's.
        a.renewal = nil
        XCTAssertEqual(effectiveRenewal(account: a, record: rec), p)
    }

    func testRenewalSoonWindow() {
        let now = Date()
        var a = Account(provider: "claude", label: "x")
        a.renewal = Renewal(date: now.addingTimeInterval(3 * 86400),
                            period: "monthly", source: "user")
        XCTAssertEqual(renewalSoon(account: a, record: nil, now: now), 3)
        XCTAssertTrue(renewalTagUrgent(3))
        XCTAssertFalse(renewalTagUrgent(4))
        a.renewal = Renewal(date: now.addingTimeInterval(30 * 86400),
                            period: "monthly", source: "user")
        XCTAssertNil(renewalSoon(account: a, record: nil, now: now))
        // Ended plans never tag.
        a.renewal = Renewal(date: now.addingTimeInterval(-86400),
                            period: "once", source: "user")
        XCTAssertNil(renewalSoon(account: a, record: nil, now: now))
    }

    func testCursorRenewalFromCycleEnd() throws {
        let json = """
        {"billingCycleStart":"2026-11-01T00:00:00Z","billingCycleEnd":"2026-12-01T00:00:00Z",
         "membershipType":"pro",
         "individualUsage":{"plan":{"totalPercentUsed":40.0}}}
        """
        let r = try CursorProvider.parse(Data(json.utf8))
        XCTAssertEqual(r.renewal?.date, isoDate("2026-12-01T00:00:00Z"))
        XCTAssertEqual(r.renewal?.period, "monthly")
        XCTAssertEqual(r.renewal?.source, "provider")
    }

    func testDevinRenewalFromPlanEnd() throws {
        let json = """
        {"userStatus":{"planStatus":{"weeklyQuotaRemainingPercent":56,
         "weeklyQuotaResetAtUnix":"1764900000",
         "planStart":"2025-11-18T00:00:00Z","planEnd":"2025-12-18T00:00:00Z"}},
         "planInfo":{"teamsTier":"TEAMS_TIER_DEVIN_MAX"}}
        """
        let r = try DevinProvider.parse(Data(json.utf8))
        XCTAssertEqual(r.renewal?.date, isoDate("2025-12-18T00:00:00Z"))
        XCTAssertEqual(r.renewal?.period, "monthly")
    }

    func testNousSubscriptionPeriodEnd() throws {
        // The wrapped snippet shape {usage_window, subscription}.
        let wrapped = """
        {"usage_window":{"gauges":[{"id":"month","used_bp":2600,
          "resets_at_ms":1767200000000}]},
         "subscription":{"current_period_end":"2026-12-15T00:00:00Z"}}
        """
        let r = try NousProvider.parseHermes(Data(wrapped.utf8))
        XCTAssertEqual(r.renewal?.date, isoDate("2026-12-15T00:00:00Z"))
        XCTAssertEqual(r.renewal?.period, "monthly")
        // The account endpoint's own shape.
        let acct = """
        {"usage_window":{"gauges":[{"id":"month","used_bp":2600,
          "resets_at_ms":1767200000000}]},
         "subscription":{"current_period_end":1797292800}}
        """
        let r2 = try NousProvider.parseAccount(Data(acct.utf8))
        XCTAssertEqual(r2.renewal?.date, Date(timeIntervalSince1970: 1_797_292_800))
        // No subscription → no provider renewal, still parses.
        let bare = """
        {"gauges":[{"id":"month","used_bp":2600,"resets_at_ms":1767200000000}]}
        """
        XCTAssertNil(try NousProvider.parseHermes(Data(bare.utf8)).renewal)
    }

    func testCodexJwtRenewalStaleness() throws {
        let home = NSTemporaryDirectory() + "codex-home-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: home + "/.codex",
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        func jwtPayload(_ until: String) -> String {
            let obj: [String: Any] = [
                "https://api.openai.com/auth":
                    ["chatgpt_subscription_active_until": until]]
            let data = try! JSONSerialization.data(withJSONObject: obj)
            let b64 = data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "e30." + b64 + ".e30"   // sig never verified
        }
        // Stale (past) subscription date → ignored.
        let stale = #"{"tokens":{"id_token":""# + jwtPayload("2020-01-01T00:00:00Z") + #""}}"#
        try stale.write(toFile: home + "/.codex/auth.json",
                        atomically: true, encoding: .utf8)
        XCTAssertNil(CodexProvider.jwtRenewal(home: home))
        // Future date → a monthly provider renewal.
        let fresh = #"{"tokens":{"id_token":""# + jwtPayload("2099-10-10T00:00:00Z") + #""}}"#
        try fresh.write(toFile: home + "/.codex/auth.json",
                        atomically: true, encoding: .utf8)
        let r = CodexProvider.jwtRenewal(home: home)
        XCTAssertEqual(r?.date, isoDate("2099-10-10T00:00:00Z"))
        XCTAssertEqual(r?.period, "monthly")
        // Missing file / no claim → nil, never throws.
        try FileManager.default.removeItem(atPath: home + "/.codex/auth.json")
        XCTAssertNil(CodexProvider.jwtRenewal(home: home))
    }

    func testShouldBeginDragOnlyAfterHold() {
        // A .first holding phase must never begin the drag (that's the click
        // regression); only the second phase may, and only once.
        XCTAssertFalse(shouldBeginDrag(secondPhaseStarted: false, dragActive: false))
        XCTAssertTrue(shouldBeginDrag(secondPhaseStarted: true, dragActive: false))
        XCTAssertFalse(shouldBeginDrag(secondPhaseStarted: true, dragActive: true))
        // The 0.35 s threshold itself.
        XCTAssertFalse(isDragPress(0.34))
        XCTAssertTrue(isDragPress(0.35))
    }

}

/// A provider stub for scan/dismissed tests. `drafts` is mutable so a test can
/// stage a second scan; `kind`/`displayName` mirror whichever key it's under.
final class MockProvider: Provider, @unchecked Sendable {
    var kind = "mock"
    let displayName = "Mock"
    var drafts: [AccountDraft]
    init(kind: String = "mock", drafts: [AccountDraft]) {
        self.kind = kind
        self.drafts = drafts
    }
    func detect() async throws -> [AccountDraft] { drafts }
    func read(account: Account) async throws -> Reading {
        Reading(windows: ["week": ReadingWindow(used: 10)])
    }

}
