import Foundation
import SQLite3

/// Cursor's month via cursor.com/api/usage-summary, signed in with the session
/// token Cursor keeps in its globalStorage state.vscdb. The DB is ~7 GB, so the
/// file is opened read-only and only the accessToken key is queried.
struct CursorProvider: Provider {
    let kind = "cursor"
    let displayName = "Cursor"

    var dbPath: String = NSHomeDirectory() + "/Library/Application Support/Cursor/User/globalStorage/state.vscdb"

    private func accessToken() -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2("file:\(dbPath)?mode=ro", &db, SQLITE_OPEN_URI | SQLITE_OPEN_READONLY, nil) == SQLITE_OK
        else { return nil }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "select value from ItemTable where key = 'cursorAuth/accessToken'",
                                 -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW,
              let c = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: c)
    }

    func detect() async throws -> [AccountDraft] {
        guard accessToken() != nil else { return [] }
        return [AccountDraft(provider: kind, label: "Cursor", config: [:],
                             key: makeDetectionKey(provider: kind, config: [:]))]
    }

    /// JWT payload `sub` is "...|user_XXXX"; the cookie is <userId>::<jwt>, URL-encoded.
    private func userID(from jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var seg = String(parts[1])
        seg += String(repeating: "=", count: (4 - seg.count % 4) % 4)
        guard let data = Data(base64Encoded: seg.replacingOccurrences(of: "-", with: "+")
                                                .replacingOccurrences(of: "_", with: "/")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = obj["sub"] as? String
        else { return nil }
        return sub.components(separatedBy: "|").last
    }

    func read(account: Account) async throws -> Reading {
        guard let jwt = accessToken(), let uid = userID(from: jwt) else {
            throw ReadError.notSignedIn("no Cursor session token in state.vscdb")
        }
        do {
            let data = try await getJSON("https://cursor.com/api/usage-summary", headers: [
                "Cookie": "WorkosCursorSessionToken=\(uid)%3A%3A\(jwt)",
                "User-Agent": "NotchUsage/1.0",
            ])
            return try Self.parse(data)
        } catch ReadError.http(401) {
            throw ReadError.notSignedIn("Cursor login expired: open Cursor to refresh")
        }
    }

    static func parse(_ data: Data) throws -> Reading {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReadError.failed("unparseable usage-summary")
        }
        let plan = (obj["individualUsage"] as? [String: Any])?["plan"] as? [String: Any] ?? [:]
        var r = Reading(plan: prettyPlan(obj["membershipType"] as? String))
        if let used = plan["totalPercentUsed"] as? Double {
            let start = isoDate(obj["billingCycleStart"] as? String)
            let end = isoDate(obj["billingCycleEnd"] as? String)
            r.windows["month"] = ReadingWindow(used: used.rounded(), resetsAt: end,
                length: (start.flatMap { s in end.map { $0.timeIntervalSince(s) } })
                    ?? windowLength(forKey: "month"))
            if let end { r.renewal = Renewal(date: end, period: "monthly", source: "provider") }
        }
        var bits: [String] = []
        if let a = plan["autoPercentUsed"] as? Double { bits.append("auto \(Int(a.rounded()))%") }
        if let a = plan["apiPercentUsed"] as? Double { bits.append("api \(Int(a.rounded()))%") }
        if let u = plan["used"] as? Double, let l = plan["limit"] as? Double {
            bits.append("\(Int(u)) of \(Int(l)) requests")
        }
        r.note = bits.isEmpty ? nil : bits.joined(separator: " · ")
        return r
    }

    static func prettyPlan(_ membership: String?) -> String? {
        guard let m = membership else { return nil }
        return m == "pro_plus" ? "Pro+" : m.replacingOccurrences(of: "_", with: " ").capitalized
    }
}
