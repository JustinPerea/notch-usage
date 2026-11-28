import Foundation

/// A plan renewal date. `source` "provider" = reported by the provider;
/// "user" = typed into Settings (a user value always wins; clearing it falls
/// back to the provider's). period: "monthly" | "yearly" | "once".
struct Renewal: Codable, Equatable {
    var date: Date
    var period: String
    var source: String
}

/// A configured account in ~/Library/Application Support/NotchUsage/accounts.json.
struct Account: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var provider: String        // the Provider.kind
    var label: String
    var config: [String: String] = [:]
    /// Plan caption kept out of the label so user renames stick ("Max 20x",
    /// "Team", "no subscription").
    var plan: String? = nil
    var hidden: Bool = false
    var order: Int = 0
    /// The user's renewal override (provider values live on the Reading).
    var renewal: Renewal? = nil

    var detectionKey: String { makeDetectionKey(provider: provider, config: config) }

    enum CodingKeys: String, CodingKey {
        case id, provider, label, config, plan, hidden, order, renewal
    }

    init(id: UUID = UUID(), provider: String, label: String,
         config: [String: String] = [:], plan: String? = nil,
         hidden: Bool = false, order: Int = 0, renewal: Renewal? = nil) {
        self.id = id
        self.provider = provider
        self.label = label
        self.config = config
        self.plan = plan
        self.hidden = hidden
        self.order = order
        self.renewal = renewal
    }

    /// Old files have no renewal; a malformed one loads as nil, never fails.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        provider = try c.decode(String.self, forKey: .provider)
        label = try c.decode(String.self, forKey: .label)
        config = (try? c.decode([String: String].self, forKey: .config)) ?? [:]
        plan = try? c.decodeIfPresent(String.self, forKey: .plan)
        hidden = (try? c.decode(Bool.self, forKey: .hidden)) ?? false
        order = (try? c.decode(Int.self, forKey: .order)) ?? 0
        renewal = (try? c.decodeIfPresent(Renewal.self, forKey: .renewal)) ?? nil
    }
}

/// Collapsed provider groups and one-line rows, kept in accounts.json under
/// "ui". A file without the key loads as nil — everything expanded.
struct UIPrefs: Codable, Equatable {
    var collapsedProviders: [String] = []
    /// Account UUIDs rendered as a single line.
    var oneLineAccounts: [String] = []
}

struct AccountsFile: Codable {
    /// Bumped when a migration has run so it never re-fights user edits.
    var schemaVersion: Int = 0
    var accounts: [Account] = []
    /// Detection keys the user deleted; scan never re-adds these until "Show
    /// dismissed" surfaces them and the user picks one.
    var dismissed: [String] = []
    var ui: UIPrefs? = nil
}

/// The last good reading per account, plus the last error — so a failed read
/// still shows the stale value with its age.
struct ReadingRecord: Codable {
    var reading: Reading?
    var readAt: Date?
    var error: String?
}

struct ReadingsFile: Codable {
    var records: [String: ReadingRecord] = [:]
}

/// On-disk state. Injectable directory so tests never touch the real file.
final class AccountsStore {
    let dir: URL

    init(dir: URL? = nil) {
        self.dir = dir ?? FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/NotchUsage")
    }

    private var accountsURL: URL { dir.appending(path: "accounts.json") }
    private var readingsURL: URL { dir.appending(path: "readings.json") }

    var schemaVersion: Int {
        loadAccounts().schemaVersion
    }

    func loadAccounts() -> AccountsFile {
        guard let data = try? Data(contentsOf: accountsURL),
              let f = try? JSONDecoder().decode(AccountsFile.self, from: data)
        else { return AccountsFile() }
        return f
    }

    func saveAccounts(_ f: AccountsFile) {
        write(f, to: accountsURL)
    }

    func loadReadings() -> ReadingsFile {
        guard let data = try? Data(contentsOf: readingsURL) else { return ReadingsFile() }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return (try? dec.decode(ReadingsFile.self, from: data)) ?? ReadingsFile()
    }

    func saveReadings(_ f: ReadingsFile) {
        write(f, to: readingsURL)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .secondsSince1970
        guard let data = try? enc.encode(value) else { return }
        let tmp = dir.appending(path: ".\(url.lastPathComponent).tmp")
        try? data.write(to: tmp)
        try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }
}
