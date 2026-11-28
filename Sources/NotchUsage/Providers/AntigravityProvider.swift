import Foundation

/// Antigravity's pools via its own `agy -p /quota` slash command (no model call).
/// Non-numeric values like "disabled" become a status window, not an error.
struct AntigravityProvider: Provider {
    let kind = "gemini"
    let displayName = "Antigravity"

    var findBinary: @Sendable (String) -> String? = { Binaries.find($0) }
    var home: String = FileManager.default.homeDirectoryForCurrentUser.path

    func detect() async throws -> [AccountDraft] {
        guard findBinary("agy") != nil else { return [] }
        return [AccountDraft(provider: kind, label: "Antigravity", config: [:],
                             key: makeDetectionKey(provider: kind, config: [:]))]
    }

    func read(account: Account) async throws -> Reading {
        guard let agy = findBinary("agy") else { throw ReadError.failed("agy not on PATH") }
        let r = try await runAsync(agy, ["-p", "/quota"], cwd: home + "/.claude/state", timeout: 45)
        guard r.code == 0 else { throw ReadError.failed("agy /quota exit \(r.code)") }
        return try Self.parse(r.stdout)
    }

    static func parse(_ text: String) throws -> Reading {
        let rows = text.split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
            .filter { $0.count >= 4 }
        guard !rows.isEmpty else { throw ReadError.failed("no quota rows in agy output") }
        var groups: [String: [String: ReadingWindow]] = [:]
        for row in rows {
            let (group, kind, left, reset) = (row[0], row[1], row[2], row[3])
            let name = kind.contains("Weekly") ? "week" : kind.contains("Five Hour") ? "5h" : kind
            if let leftN = Double(left.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "%", with: "")) {
                groups[group.trimmingCharacters(in: .whitespaces), default: [:]][name] =
                    ReadingWindow(used: (100 - leftN).rounded(), resetsAt: isoDate(reset),
                                  length: windowLength(forKey: name))
            } else {
                groups[group.trimmingCharacters(in: .whitespaces), default: [:]][name] =
                    ReadingWindow(status: left.trimmingCharacters(in: .whitespaces))
            }
        }
        return Reading(groups: groups)
    }
}
