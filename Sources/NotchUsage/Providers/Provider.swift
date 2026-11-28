import Foundation

/// One usage window for one account (5h, day, week, month, or a scoped variant
/// like "week · Fable").
struct ReadingWindow: Codable, Equatable {
    var used: Double?      // percent used, 0...100
    var resetsAt: Date?
    var status: String?    // non-numeric state such as Antigravity's "disabled"
    /// Window length in seconds; drives the pace tick. Nil = unknown, no tick.
    var length: TimeInterval?
    /// Provider-marked binding window for the headline number.
    var isActive = false
    var severity: String?

    var left: Double? { used.map { max(0, 100 - $0) } }

    /// Share of the window's time still unelapsed: (resetsAt - now) / length,
    /// clamped 0...1. Nil when the length or reset isn't known (no tick).
    func paceRemaining(now: Date) -> Double? {
        guard let length, length > 0, let resetsAt else { return nil }
        return min(max(resetsAt.timeIntervalSince(now) / length, 0), 1)
    }

    /// True when the share left is below the share of time remaining — the
    /// account is burning the window faster than it elapses. An exhausted
    /// window (0 left) is out, not fast.
    func aheadOfPace(now: Date) -> Bool {
        guard let left, left > 0, let pace = paceRemaining(now: now) else { return false }
        return left < pace * 100
    }

    enum CodingKeys: String, CodingKey {
        case used, resetsAt, status, length, isActive, severity
    }

    init(used: Double? = nil, resetsAt: Date? = nil, status: String? = nil,
         length: TimeInterval? = nil, isActive: Bool = false, severity: String? = nil) {
        self.used = used; self.resetsAt = resetsAt; self.status = status
        self.length = length; self.isActive = isActive; self.severity = severity
    }

    init(from decoder: Decoder) throws {
        // Newer fields must not break decoding readings.json written by older builds.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        used = try c.decodeIfPresent(Double.self, forKey: .used)
        resetsAt = try c.decodeIfPresent(Date.self, forKey: .resetsAt)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        length = try c.decodeIfPresent(TimeInterval.self, forKey: .length)
        isActive = try c.decodeIfPresent(Bool.self, forKey: .isActive) ?? false
        severity = try c.decodeIfPresent(String.self, forKey: .severity)
    }
}

/// Window length in seconds for a known window key; nil when unknown.
func windowLength(forKey key: String) -> TimeInterval? {
    switch key {
    case "5h": return 5 * 3600
    case "day": return 86400
    case "week": return 7 * 86400
    case "month": return 30 * 86400   // no provider start → assume 30 days
    default:
        if key.hasPrefix("week") { return 7 * 86400 }      // "week · Fable" etc.
        if key.hasSuffix("h"), let n = Double(key.dropLast()) { return n * 3600 }
        return nil
    }
}

/// One successful read of one account.
struct Reading: Codable, Equatable {
    var plan: String?
    var note: String?      // credits, request counts, paused reason
    /// Provider-reported plan renewal (nil = the provider doesn't say).
    var renewal: Renewal? = nil
    /// "monthly"/"yearly" when the provider reports a billing period but no
    /// renewal date (Krea) — preselects the period in the renewal editor.
    var billingPeriod: String? = nil
    /// Windows keyed "5h" | "day" | "week" | "month".
    var windows: [String: ReadingWindow] = [:]
    /// Optional sub-groups (Antigravity pools): group name -> same window keys.
    var groups: [String: [String: ReadingWindow]]?
}

/// What a provider's `detect()` proposes; the user can dismiss, rename, hide or delete it.
struct AccountDraft: Identifiable {
    var provider: String
    var label: String
    var config: [String: String]
    var plan: String? = nil
    var hidden: Bool = false
    /// Stable identity for the `dismissed` list — same value the AccountsStore
    /// derives for the stored account, so a deleted account is never re-added.
    var key: String
    var id: String { key }
}

protocol Provider: Sendable {
    var kind: String { get }        // matches providerBundleIDs for the icon
    var displayName: String { get }
    func detect() async throws -> [AccountDraft]
    /// Fresh plan caption for a stored account (nil = keep what's there).
    func accountPlan(_ account: Account) -> String?
    func read(account: Account) async throws -> Reading
}

/// Anything that can make a row look bad without crashing the refresh.
enum ReadError: LocalizedError {
    case notSignedIn(String)   // credentials missing or expired — tell the user how to fix it
    case rateLimited           // keep the last reading, mark it stale
    case http(Int)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn(let m): return m
        case .rateLimited: return "rate limited"
        case .http(let c): return "HTTP \(c)"
        case .failed(let m): return m
        }
    }
}

/// Detection keys identify a discovered install, not a user account: provider +
/// sorted config, so scanning recognizes "the same thing" across runs.
func makeDetectionKey(provider: String, config: [String: String]) -> String {
    provider + ":" + config.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ",")
}

extension Provider {
    /// Fresh plan caption for a stored account (nil = keep what's there).
    /// Default: nothing to report.
    func accountPlan(_ account: Account) -> String? { nil }
}
