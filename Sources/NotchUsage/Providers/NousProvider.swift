import Foundation

/// Nous Portal gauges. The access token in ~/.hermes/auth.json is used as-is.
/// When it's expired, Hermes's own python refreshes it: the launcher chain is followed to a python binary so the refresh runs
/// inside Hermes's own code, never ours. If Hermes isn't there, the account is
/// reported signed-out.
struct NousProvider: Provider {
    let kind = "nous"
    let displayName = "Nous Portal"

    var authPath: String = NSHomeDirectory() + "/.hermes/auth.json"
    var hermesAgentDir: String = NSHomeDirectory() + "/.hermes/hermes-agent"

    private func auth() -> (token: String, expiresAt: Date?, portal: String)? {
        guard let data = FileManager.default.contents(atPath: authPath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nous = (obj["providers"] as? [String: Any])?["nous"] as? [String: Any],
              let token = nous["access_token"] as? String
        else { return nil }
        var exp: Date? = nil
        if let e = nous["expires_at"] as? Double { exp = Date(timeIntervalSince1970: e) }
        else if let e = nous["expires_at"] as? String {
            exp = isoDate(e) ?? Double(e).map { Date(timeIntervalSince1970: $0) }
        }
        let portal = (nous["portal_base_url"] as? String) ?? "https://portal.nousresearch.com"
        return (token, exp, portal)
    }

    func detect() async throws -> [AccountDraft] {
        guard auth() != nil else { return [] }
        return [AccountDraft(provider: kind, label: "Nous Portal", config: [:],
                             key: makeDetectionKey(provider: kind, config: [:]))]
    }

    /// Follow the `hermes` launcher to a python: shebang lines, then `exec ...`
    /// lines, until a path containing "python" turns up. Depth-capped.
    private func hermesPython() -> String? {
        var path = Binaries.find("hermes")
        for _ in 0..<4 {
            guard let p = path else { return nil }
            if p.contains("python") { return p }
            guard let text = FileManager.default.contents(atPath: p)
                .flatMap({ String(data: $0, encoding: .utf8) })
            else { return nil }
            let first = text.split(separator: "\n").first.map(String.init) ?? ""
            var next: String? = nil
            if first.hasPrefix("#!") {
                next = first.dropFirst(2).split(separator: " ").last.map(String.init)
            } else if let exec = text.split(separator: "\n")
                .first(where: { $0.hasPrefix("exec ") }) {
                next = exec.dropFirst(5).split(separator: " ").first.map(String.init)
            }
            guard let n = next else { return nil }
            path = n
        }
        return nil
    }

    func read(account: Account) async throws -> Reading {
        guard let a = auth() else {
            throw ReadError.notSignedIn("no Nous token in Hermes auth.json")
        }
        let expired = a.expiresAt.map { $0.timeIntervalSinceNow < 60 } ?? false
        if !expired {
            let data = try await getJSON(a.portal + "/api/oauth/account",
                                         headers: ["Authorization": "Bearer \(a.token)"])
            return try Self.parseAccount(data)
        }
        // Expired: let Hermes's own code do the refresh.
        let python = hermesPython() ?? [hermesAgentDir + "/.venv/bin/python"]
            .first { FileManager.default.fileExists(atPath: $0) }
        guard let python else {
            throw ReadError.notSignedIn("Sign-in expired: open Hermes to refresh")
        }
        let snippet = """
        import json, dataclasses
        from hermes_cli.nous_account import get_nous_portal_account_info
        info = get_nous_portal_account_info(force_fresh=True)
        sub = getattr(info, "subscription", None)
        print(json.dumps({"usage_window": dataclasses.asdict(info.usage_window) if info.usage_window else None,
                          "subscription": dataclasses.asdict(sub) if sub else None}, default=str))
        """
        let r = try await runAsync(python, ["-c", snippet], cwd: hermesAgentDir, timeout: 30)
        guard r.code == 0, let last = r.stdout.split(separator: "\n").last,
              let jsonData = String(last).data(using: .utf8) else {
            throw ReadError.failed("hermes nous read failed")
        }
        return try Self.parseHermes(jsonData)
    }

    /// The account endpoint's own usage_window shape.
    static func parseAccount(_ data: Data) throws -> Reading {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReadError.failed("unparseable account response")
        }
        guard let uw = obj["usage_window"] as? [String: Any] else {
            throw ReadError.notSignedIn("no usage window on this Nous account")
        }
        var r = try parseUsageWindow(uw)
        r.renewal = subscriptionRenewal(obj["subscription"] as? [String: Any])
        return r
    }

    /// The same shape as returned by hermes_cli's dataclass dump.
    static func parseHermes(_ data: Data) throws -> Reading {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReadError.failed("unparseable hermes output")
        }
        // Newer snippets wrap the window in {usage_window, subscription}; an old
        // dump is the bare window dict.
        let uw = (obj["usage_window"] as? [String: Any]) ?? obj
        guard !(uw.isEmpty) else {
            throw ReadError.notSignedIn("no usage window on this Nous account")
        }
        var r = try parseUsageWindow(uw)
        r.renewal = subscriptionRenewal(obj["subscription"] as? [String: Any])
        return r
    }

    /// subscription.current_period_end (ISO or epoch seconds) -> monthly renewal.
    private static func subscriptionRenewal(_ sub: [String: Any]?) -> Renewal? {
        guard let v = sub?["current_period_end"] else { return nil }
        let d: Date? = (v as? String).flatMap(isoDate)
            ?? (v as? Double).map { Date(timeIntervalSince1970: $0) }
        return d.map { Renewal(date: $0, period: "monthly", source: "provider") }
    }

    private static func parseUsageWindow(_ uw: [String: Any]) throws -> Reading {
        var r = Reading()
        for g in uw["gauges"] as? [[String: Any]] ?? [] {
            guard let id = g["id"] as? String, ["day", "week", "month"].contains(id),
                  let bp = g["used_bp"] as? Double
            else { continue }
            let resets = (g["resets_at_ms"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
            r.windows[id] = ReadingWindow(used: (bp / 100).rounded(), resetsAt: resets,
                                          length: windowLength(forKey: id))
        }
        if let p = uw["paused_reason"] as? String, !p.isEmpty {
            r.note = "paused: \(p)"
        }
        guard !r.windows.isEmpty else { throw ReadError.failed("no gauges in the usage window") }
        return r
    }
}
