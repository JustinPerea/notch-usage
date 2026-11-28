import Foundation

/// One account per Claude Code config dir. The login lives in a Keychain item
/// Claude Code wrote — "Claude Code-credentials" for ~/.claude, suffixed with
/// the first 8 sha256 hex of the absolute dir path otherwise. The token is only
/// ever held in memory. On 401 we never refresh another app's login: the usage
/// endpoint rejects what `claude auth status` still calls valid (measured on
/// this code path), so the user has to re-sign in Claude Code itself.
struct ClaudeProvider: Provider {
    let kind = "claude"
    let displayName = "Claude"

    /// Injectable for tests; production uses keychainExists via /usr/bin/security.
    var itemExists: @Sendable (String) -> Bool = keychainExists
    var home: String = FileManager.default.homeDirectoryForCurrentUser.path

    func detect() async throws -> [AccountDraft] {
        var dirs = [home + "/.claude"]
        let fm = FileManager.default
        for entry in (try? fm.contentsOfDirectory(atPath: home)) ?? []
        where entry.hasPrefix(".claude-") {
            let p = home + "/" + entry
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
                dirs.append(p)
            }
        }
        let profiles = home + "/.claude-profiles"
        for entry in (try? fm.contentsOfDirectory(atPath: profiles)) ?? [] {
            let p = profiles + "/" + entry
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
                dirs.append(p)
            }
        }
        return dirs.compactMap { dir in
            let svc = claudeKeychainService(configDir: dir, home: home)
            guard itemExists(svc) else { return nil }
            let oauth = oauthAccount(forDir: dir)
            return AccountDraft(provider: kind, label: label(forDir: dir),
                                config: ["dir": dir],
                                plan: planCaption(oauth),
                                hidden: isUnsubscribed(oauth),
                                key: makeDetectionKey(provider: kind, config: ["dir": dir]))
        }
    }

    func oauthAccount(forDir dir: String) -> [String: Any]? {
        let jsonPath = dir == home + "/.claude" ? home + "/.claude.json" : dir + "/.claude.json"
        guard let data = FileManager.default.contents(atPath: jsonPath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj["oauthAccount"] as? [String: Any]
    }

    /// Label from oauthAccount.emailAddress in .claude.json; for ~/.claude the
    /// file lives at ~/.claude.json, everywhere else inside the dir. The plan
    /// is carried separately so it never fights the user's renames.
    func label(forDir dir: String) -> String {
        (oauthAccount(forDir: dir)?["emailAddress"] as? String)
            ?? URL(filePath: dir).lastPathComponent
    }

    /// Plan caption from oauthAccount: team/enterprise/pro names, "Max" with
    /// its rate-limit multiplier, or "no subscription" for billingType none.
    func planCaption(_ oauth: [String: Any]?) -> String? {
        guard let oauth else { return nil }
        if (oauth["billingType"] as? String) == "none" { return "no subscription" }
        switch oauth["organizationType"] as? String {
        case "claude_team": return "Team"
        case "claude_enterprise": return "Enterprise"
        case "claude_pro": return "Pro"
        case "claude_max":
            var caption = "Max"
            for key in ["organizationRateLimitTier", "userRateLimitTier"] {
                guard let tier = oauth[key] as? String else { continue }
                if tier.contains("max_5x") { caption += " 5x" }
                else if tier.contains("max_20x") { caption += " 20x" }
            }
            return caption
        default: return nil
        }
    }

    func isUnsubscribed(_ oauth: [String: Any]?) -> Bool {
        (oauth?["billingType"] as? String) == "none"
    }

    /// Store hook: recompute the caption at each read so plan changes show up.
    func accountPlan(_ account: Account) -> String? {
        guard let dir = account.config["dir"] else { return nil }
        return planCaption(oauthAccount(forDir: dir))
    }

    func read(account: Account) async throws -> Reading {
        guard let dir = account.config["dir"] else { throw ReadError.failed("no dir configured") }
        let svc = claudeKeychainService(configDir: dir, home: home)
        guard let blob = keychainRead(service: svc),
              let data = blob.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String
        else { throw ReadError.notSignedIn("no Claude login for \(URL(filePath: dir).lastPathComponent)") }
        do {
            let data = try await getJSON("https://api.anthropic.com/api/oauth/usage", headers: [
                "Authorization": "Bearer \(token)",
                "anthropic-beta": "oauth-2025-04-20",
                "Accept": "application/json",
            ])
            return try Self.parse(data)
        } catch ReadError.http(401) {
            throw ReadError.notSignedIn("Sign-in expired: run Claude Code on this account to refresh it")
        }
    }

    static func parse(_ data: Data) throws -> Reading {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReadError.failed("unparseable usage response")
        }
        var r = Reading()
        if let limits = obj["limits"] as? [[String: Any]], !limits.isEmpty {
            // Rich form: kinds session / weekly_all / weekly_scoped, each with
            // percent used, resets_at, is_active and severity.
            for e in limits {
                guard let kind = e["kind"] as? String else { continue }
                let label: String
                switch kind {
                case "session": label = "5h"
                case "weekly_all": label = "week"
                case "weekly_scoped":
                    let scope = e["scope"] as? [String: Any]
                    let model = (scope?["model"] as? [String: Any])?["display_name"] as? String
                    let scopeName = model ?? scope?["surface"] as? String ?? "scoped"
                    label = "week · \(scopeName)"
                default: continue
                }
                r.windows[label] = ReadingWindow(
                    used: (e["percent"] as? Double).map { $0.rounded() },
                    resetsAt: isoDate(e["resets_at"] as? String),
                    length: windowLength(forKey: label),
                    isActive: e["is_active"] as? Bool ?? false,
                    severity: e["severity"] as? String)
            }
        }
        if r.windows.isEmpty {
            if let w = obj["five_hour"] as? [String: Any] {
                r.windows["5h"] = ReadingWindow(used: (w["utilization"] as? Double).map { $0.rounded() },
                                              resetsAt: isoDate(w["resets_at"] as? String),
                                              length: windowLength(forKey: "5h"))
            }
            if let w = obj["seven_day"] as? [String: Any] {
                r.windows["week"] = ReadingWindow(used: (w["utilization"] as? Double).map { $0.rounded() },
                                                resetsAt: isoDate(w["resets_at"] as? String),
                                                length: windowLength(forKey: "week"))
            }
        }
        if let extra = obj["extra_usage"] as? [String: Any], extra["is_enabled"] as? Bool == true,
           let used = extra["used_credits"] as? Double, let limit = extra["monthly_limit"] as? Double {
            let places = (extra["decimal_places"] as? Int) ?? 2
            let currency = extra["currency"] as? String ?? ""
            r.note = String(format: "extra usage %.\(places)f of %.\(places)f %@", used, limit, currency)
                .trimmingCharacters(in: .whitespaces)
        }
        guard r.windows["week"] != nil || r.windows.keys.contains(where: { $0.hasPrefix("week") })
        else { throw ReadError.failed("no weekly window in the answer") }
        return r
    }
}
