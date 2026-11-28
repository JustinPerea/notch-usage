import Foundation

/// kind → bundle id of the app whose icon represents that provider.
/// Resolved at runtime via NSWorkspace; nothing is bundled.
let providerBundleIDs: [String: String] = [
    "claude": "com.anthropic.claudefordesktop",
    "codex": "com.openai.codex",
    "cursor": "com.todesktop.230313mzl4w4u92",
    "devin": "com.exafunction.windsurf",
    "nous": "com.nousresearch.hermes",
    "gemini": "com.google.antigravity",
]

private let windowOrder = ["5h", "day", "week", "month"]

/// The app clock — swapped out by --now=<epoch> (renders/tests) so relative
/// times ("resets in…", "read N min ago", pace) are deterministic.
/// Set once at launch before any reads; tests set and restore it.
nonisolated(unsafe) var nowProvider: @Sendable () -> Date = { Date() }

func orderedWindows(_ w: [String: ReadingWindow]) -> [(label: String, window: ReadingWindow)] {
    var out = windowOrder.compactMap { k in w[k].map { (k, $0) } }
    out += w.keys.filter { !windowOrder.contains($0) }.sorted()
        .compactMap { k in w[k].map { (k, $0) } }
    return out
}

struct UsageRow: Identifiable {
    var id: String
    var accountID: UUID
    var kind: String
    var title: String
    var plan: String?
    var caption: String?
    var note: String?
    /// Full tooltip text (complete email when the title is domain-trimmed,
    /// the error otherwise).
    var tooltip: String?
    var windows: [(label: String, window: ReadingWindow)]
    var ok: Bool
    var error: String?
    var readAt: Date?
    /// Effective renewal (user override or provider-reported).
    var renewal: Renewal?
    /// Days until renewal when within 7 (drives the title caption tag).
    var renewalSoonDays: Int?

    /// The window driving the headline number: the provider-marked is_active
    /// window when one exists, otherwise the least-left window.
    var binding: (label: String, window: ReadingWindow)? {
        if let active = windows.first(where: { $0.window.isActive && $0.window.left != nil }) {
            return active
        }
        return windows
            .filter { $0.window.left != nil }
            .min { ($0.window.left ?? .infinity) < ($1.window.left ?? .infinity) }
    }

    var staleTag: String? {
        guard !ok else { return nil }
        return readAt != nil ? "stale" : "error"
    }
}

/// Display names for provider error copy ("Rate limited by Anthropic").
let providerDisplayNames: [String: String] = [
    "claude": "Anthropic", "codex": "OpenAI", "cursor": "Cursor",
    "devin": "Devin", "nous": "Nous", "gemini": "Google",
]

/// "2h ago" / "45m ago" / "3d ago" for error copy.
func ageText(_ date: Date, now: Date) -> String {
    let s = -date.timeIntervalSince(now)
    let mins = Int(s / 60)
    if mins < 1 { return "just now" }
    if mins < 120 { return "\(max(mins,1))m ago" }
    let h = mins / 60
    if h < 48 { return "\(h)h ago" }
    return "\(h / 24)d ago"
}

/// Human copy for an account's last error: what happened and when it clears.
func friendlyError(_ error: String, provider: String, readAt: Date?, now: Date) -> String {
    if error.localizedCaseInsensitiveContains("rate limited") {
        let name = providerDisplayNames[provider] ?? provider.capitalized
        let lastRead = readAt.map { "last read \(ageText($0, now: now))" } ?? "never read"
        return "Rate limited by \(name) · retry in 5 min · \(lastRead)"
    }
    if error.localizedCaseInsensitiveContains("sign-in expired") {
        return "Sign-in expired · run Claude Code on this account"
    }
    return error
}

/// The small caption shown next to/under the title: the plan, plus the config
/// dir name when another account shares the label ("Team · .claude-justin").
func accountCaption(_ account: Account, among all: [Account]) -> String? {
    var parts: [String] = []
    if let plan = account.plan, !plan.isEmpty { parts.append(plan) }
    if all.contains(where: { $0.id != account.id && $0.label == account.label }),
       let dir = account.config["dir"] {
        parts.append(URL(filePath: dir).lastPathComponent)
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
}

/// When two or more visible accounts share an email domain, show only the
/// local part as the title (the full address goes to the tooltip). A label
/// that isn't an email — e.g. a user's own rename — always shows as is.
func displayTitle(_ label: String, among visible: [Account]) -> String {
    let parts = label.split(separator: "@")
    guard parts.count == 2 else { return label }
    let domain = String(parts[1])
    let sameDomain = visible.filter {
        $0.label.split(separator: "@").count == 2 && $0.label.hasSuffix("@\(domain)")
    }
    return sameDomain.count >= 2 ? String(parts[0]) : label
}

/// One row per account, except Antigravity which gets one row per pool group.
/// The next occurrence of a renewal date, rolled forward by its period.
/// "once" dates in the past return nil (shown as "ended"). Month-end days
/// clamp to the target month's last day (Jan 31 -> Feb 28/29).
func nextRenewal(date: Date, period: String, now: Date) -> Date? {
    if period == "once" { return date > now ? date : nil }
    let cal = Calendar.current
    let day = cal.component(.day, from: date)
    let step = period == "monthly" ? 1 : 12
    var y = cal.component(.year, from: date), m = cal.component(.month, from: date)
    for _ in 0..<1200 {
        var c = DateComponents()
        c.year = y; c.month = m; c.day = 1
        guard let first = cal.date(from: c),
              let span = cal.range(of: .day, in: .month, for: first) else { return nil }
        c.day = min(day, span.count)
        guard let d = cal.date(from: c) else { return nil }
        if d > now { return d }
        m += step
        while m > 12 { m -= 12; y += 1 }
    }
    return nil
}

/// A user's renewal override wins; clearing it falls back to the provider's.
func effectiveRenewal(account: Account, record: ReadingRecord?) -> Renewal? {
    account.renewal ?? record?.reading?.renewal
}

/// Days until the next renewal when within 7, else nil (drives "renews in Nd").
func renewalSoon(account: Account, record: ReadingRecord?, now: Date) -> Int? {
    guard let r = effectiveRenewal(account: account, record: record) else { return nil }
    guard let next = nextRenewal(date: r.date, period: r.period, now: now) else { return nil }
    let days = Int(ceil(next.timeIntervalSince(now) / 86400))
    return (0...7).contains(days) ? days : nil
}

/// The title tag turns amber at <= 3 days.
func renewalTagUrgent(_ days: Int) -> Bool { days <= 3 }

func buildRows(accounts: [Account], records: [UUID: ReadingRecord],
               now: Date = nowProvider()) -> [UsageRow] {
    let visible = accounts.filter { !$0.hidden }
    return visible
        .sorted { $0.order < $1.order }
        .flatMap { account -> [UsageRow] in
            let rec = records[account.id]
            let ok = rec?.error == nil && rec?.reading != nil
            let title = displayTitle(account.label, among: visible)
            let note = rec?.error.map { friendlyError($0, provider: account.provider,
                                                      readAt: rec?.readAt, now: now) }
                ?? rec?.reading?.note
            func row(_ id: String, title: String,
                     windows: [(label: String, window: ReadingWindow)]) -> UsageRow {
                UsageRow(id: id, accountID: account.id, kind: account.provider,
                         title: title, plan: rec?.reading?.plan,
                         caption: accountCaption(account, among: accounts),
                         note: note,
                         tooltip: rec?.error ?? (title != account.label ? account.label : nil),
                         windows: windows, ok: ok, error: rec?.error, readAt: rec?.readAt,
                         renewal: effectiveRenewal(account: account, record: rec),
                         renewalSoonDays: renewalSoon(account: account, record: rec, now: now))
            }
            if let groups = rec?.reading?.groups, !groups.isEmpty {
                return groups.sorted(by: { $0.key < $1.key }).map { name, g in
                    row("\(account.id.uuidString):\(name)",
                        title: "\(account.label): \(name)",
                        windows: orderedWindows(g))
                }
            }
            return [row(account.id.uuidString, title: title,
                        windows: orderedWindows(rec?.reading?.windows ?? [:]))]
        }
}

/// One line of the Claude summary strip ("5-hour" or "Weekly").
struct ClaudeSummaryLine: Equatable {
    var kind: String          // "5-hour" | "Weekly"
    var bestLabel: String?    // local part of the email of the seat with most left
    var bestLeft: Double?
    var underThreshold: Int   // seats under `threshold`% left
    var total: Int            // readable seats for that window
    var unread: Int           // visible seats skipped (stale or error)
}

/// Summary of the visible Claude seats for the main panel strip. Returns two
/// lines only when 2+ Claude accounts are visible; a line is nil-ish (best nil)
/// when no seat reports that window.
func claudeSummary(accounts: [Account], records: [UUID: ReadingRecord],
                   threshold: Double = 15) -> [ClaudeSummaryLine] {
    let seats = accounts.filter { $0.provider == "claude" && !$0.hidden }
    guard seats.count >= 2 else { return [] }
    return [("5h", "5-hour"), ("week", "Weekly")].map { key, kind in
        var bestLabel: String?, bestLeft: Double?, under = 0, total = 0, unread = 0
        for seat in seats {
            let rec = records[seat.id]
            let ok = rec?.error == nil && rec?.reading != nil
            guard ok, let w = rec?.reading?.windows[key], let left = w.left else {
                unread += 1; continue
            }
            total += 1
            if left < threshold { under += 1 }
            if bestLeft == nil || left > bestLeft! {
                bestLeft = left
                bestLabel = seat.label.components(separatedBy: "@").first ?? seat.label
            }
        }
        return ClaudeSummaryLine(kind: kind, bestLabel: bestLabel, bestLeft: bestLeft,
                                 underThreshold: under, total: total, unread: unread)
    }
}

/// Runs of same-provider rows, in display order. A group with 2+ rows gets a
/// disclosure header and can collapse into a single summary row.
struct ProviderRowGroup {
    var kind: String
    var rows: [UsageRow]
    var collapsible: Bool { rows.count >= 2 }
}

func rowGroups(_ rows: [UsageRow]) -> [ProviderRowGroup] {
    var out: [ProviderRowGroup] = []
    for r in rows {
        if out.last?.kind == r.kind { out[out.count - 1].rows.append(r) }
        else { out.append(ProviderRowGroup(kind: r.kind, rows: [r])) }
    }
    return out
}

/// What a collapsed group shows: best seat for the headline (highest % left,
/// ties go to the later reset), best-per-window mini bars, low/not-read counts.
struct ProviderGroupSummary {
    var count = 0
    var unread = 0
    var low = 0
    var bestWindowLabel: String?
    var bestLeft: Double?
    /// The best account's (already domain-trimmed) row title.
    var bestTitle: String?
    var minis: [(label: String, window: ReadingWindow)] = []
    /// Days until the soonest member renewal when within 7.
    var renewalSoonDays: Int?
}

func providerGroupSummary(_ group: ProviderRowGroup) -> ProviderGroupSummary {
    var s = ProviderGroupSummary(count: group.rows.count)
    let ok = group.rows.filter(\.ok)
    s.unread = group.rows.count - ok.count
    s.low = ok.filter { ($0.binding?.window.left ?? 100) < 15 }.count
    var best: (row: UsageRow, b: (label: String, window: ReadingWindow))?
    for r in ok {
        guard let b = r.binding else { continue }
        if let cur = best {
            let l = b.window.left ?? 0, cl = cur.b.window.left ?? 0
            let later = (b.window.resetsAt ?? .distantPast) > (cur.b.window.resetsAt ?? .distantPast)
            if l > cl || (l == cl && later) { best = (r, b) }
        } else {
            best = (r, b)
        }
    }
    if let best {
        s.bestWindowLabel = best.b.label
        s.bestLeft = best.b.window.left
        // Pool rows are titled "<Provider>: <pool>"; the summary already names the provider.
        let t = best.row.title
        s.bestTitle = t.range(of: ": ").map { String(t[$0.upperBound...]) } ?? t
    }
    if group.kind == "claude" {
        // One mini bar per canonical window — the best seat for each.
        for key in ["5h", "week"] {
            var bestW: ReadingWindow?
            for r in ok {
                guard let w = r.windows.first(where: { $0.label == key })?.window,
                      w.left != nil else { continue }
                if bestW == nil || (w.left ?? 0) > (bestW!.left ?? 0) { bestW = w }
            }
            if let bestW { s.minis.append((key, bestW)) }
        }
    } else {
        // One mini bar per row's binding window (e.g. Antigravity pools).
        for r in ok.prefix(3) {
            if let b = r.binding { s.minis.append((b.label, b.window)) }
        }
    }
    s.renewalSoonDays = group.rows.compactMap(\.renewalSoonDays).min()
    s.renewalSoonDays = group.rows.compactMap(\.renewalSoonDays).min()
    return s
}
