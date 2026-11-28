import Foundation

/// Devin weekly (and daily, unless the plan hides it) quota through the
/// seat-management endpoint the Devin CLI itself uses. The key lives in
/// credentials.toml; only the two needed keys are parsed.
struct DevinProvider: Provider {
    let kind = "devin"
    let displayName = "Devin"

    var credentialsPath: String = NSHomeDirectory() + "/.local/share/devin/credentials.toml"

    private func credentials() -> (key: String, url: String)? {
        guard let text = FileManager.default.contents(atPath: credentialsPath)
            .flatMap({ String(data: $0, encoding: .utf8) })
        else { return nil }
        // Flat `key = "value"` pairs are all this file needs.
        var vals: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let k = parts[0].trimmingCharacters(in: .whitespaces)
            let v = parts[1].trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            vals[k] = v
        }
        guard let key = vals["windsurf_api_key"], let url = vals["api_server_url"],
              !key.isEmpty, !url.isEmpty
        else { return nil }
        return (key, url)
    }

    func detect() async throws -> [AccountDraft] {
        guard credentials() != nil else { return [] }
        return [AccountDraft(provider: kind, label: "Devin", config: [:],
                             key: makeDetectionKey(provider: kind, config: [:]))]
    }

    func read(account: Account) async throws -> Reading {
        guard let creds = credentials() else {
            throw ReadError.notSignedIn("no windsurf_api_key in credentials.toml")
        }
        let meta: [String: Any] = ["apiKey": creds.key, "ideName": "devin-cli", "ideVersion": "3000.15.14",
                                   "extensionName": "devin-cli", "extensionVersion": "3000.15.14", "locale": "en"]
        let body = try JSONSerialization.data(withJSONObject: ["metadata": meta])
        let data = try await postJSON(
            creds.url + "/exa.seat_management_pb.SeatManagementService/GetUserStatus",
            headers: ["Content-Type": "application/json", "Connect-Protocol-Version": "1"],
            body: body)
        return try Self.parse(data)
    }

    static func parse(_ data: Data) throws -> Reading {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReadError.failed("unparseable GetUserStatus answer")
        }
        let ps = (obj["userStatus"] as? [String: Any])?["planStatus"] as? [String: Any] ?? [:]
        let pi = obj["planInfo"] as? [String: Any] ?? [:]
        let tier = pi["teamsTier"] as? String ?? ""
        var r = Reading(plan: tier.hasSuffix("DEVIN_MAX") ? "Devin Max" : (tier.isEmpty ? nil : tier))

        func epoch(_ v: Any?) -> Date? {
            // The reset fields arrive as decimal strings, not numbers.
            guard let v else { return nil }
            let n: Double? = (v as? Double) ?? (v as? String).flatMap(Double.init)
            return n.map { Date(timeIntervalSince1970: $0) }
        }
        func remaining(_ v: Any?) -> Double? {
            (v as? Double) ?? (v as? String).flatMap(Double.init)
        }

        if let left = remaining(ps["weeklyQuotaRemainingPercent"]) {
            r.windows["week"] = ReadingWindow(used: (100 - left).rounded(),
                                            resetsAt: epoch(ps["weeklyQuotaResetAtUnix"]),
                                            length: windowLength(forKey: "week"))
        }
        if pi["hideDailyQuota"] as? Bool != true, let left = remaining(ps["dailyQuotaRemainingPercent"]) {
            r.windows["day"] = ReadingWindow(used: (100 - left).rounded(),
                                           resetsAt: epoch(ps["dailyQuotaResetAtUnix"]),
                                           length: windowLength(forKey: "day"))
        }
        if let end = isoDate(ps["planEnd"] as? String) {
            r.renewal = Renewal(date: end, period: "monthly", source: "provider")
        }
        guard !r.windows.isEmpty else { throw ReadError.failed("no quota fields in the answer") }
        return r
    }
}
