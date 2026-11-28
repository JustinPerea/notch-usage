import Foundation

/// ChatGPT/Codex quota via `codex app-server` JSON-RPC (Codex refreshes its own
/// token). Same three-message handshake as the shell version: initialize,
/// initialized, account/rateLimits/read.
struct CodexProvider: Provider {
    let kind = "codex"
    let displayName = "Codex"

    var home: String = FileManager.default.homeDirectoryForCurrentUser.path
    var findBinary: @Sendable (String) -> String? = { Binaries.find($0) }

    func detect() async throws -> [AccountDraft] {
        guard findBinary("codex") != nil,
              FileManager.default.fileExists(atPath: home + "/.codex/auth.json")
        else { return [] }
        return [AccountDraft(provider: kind, label: "Codex", config: [:],
                             key: makeDetectionKey(provider: kind, config: [:]))]
    }

    func read(account: Account) async throws -> Reading {
        guard let codex = findBinary("codex") else {
            throw ReadError.failed("codex not on PATH")
        }
        var r = try await Self.query(codex)
        r.renewal = Self.jwtRenewal(home: home)
        return r
    }

    /// The id_token's chatgpt_subscription_active_until claim, decoded without
    /// verifying the signature (display only). Stale (past) dates return nil.
    static func jwtRenewal(home: String, now: Date = nowProvider()) -> Renewal? {
        guard let data = FileManager.default.contents(atPath: home + "/.codex/auth.json"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let jwt = ((obj["tokens"] as? [String: Any])?["id_token"] as? String)?
                .split(separator: ".").dropFirst().first,
              let claims = jwtClaims(String(jwt)),
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let v = auth["chatgpt_subscription_active_until"] else { return nil }
        let d: Date? = (v as? String).flatMap(isoDate)
            ?? (v as? Double).map { Date(timeIntervalSince1970: $0) }
        guard let d, d > now else { return nil }
        return Renewal(date: d, period: "monthly", source: "provider")
    }

    /// base64url-decodes a JWT payload segment into a dictionary.
    static func jwtClaims(_ segment: String) -> [String: Any]? {
        var b64 = segment.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Data buffer fed by a Pipe readabilityHandler.
    private final class LineCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var buf = Data()
        func append(_ d: Data) { lock.lock(); buf.append(d); lock.unlock() }
        func drain() -> Data { lock.lock(); defer { lock.unlock() }; let b = buf; buf = Data(); return b }
    }

    /// The app-server answers only while stdin stays open (closing early kills
    /// the session), so this keeps the pipe open and reads lines until id 2.
    private static func query(_ codex: String) async throws -> Reading {
        try await Task.detached {
            let p = Process()
            p.executableURL = URL(filePath: codex)
            p.arguments = ["app-server"]
            let input = Pipe(), out = Pipe()
            p.standardInput = input
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            let collector = LineCollector()
            out.fileHandleForReading.readabilityHandler = { h in collector.append(h.availableData) }
            defer {
                out.fileHandleForReading.readabilityHandler = nil
                p.terminate()
            }
            try p.run()
            let transcript = """
            {"id":1,"method":"initialize","params":{"clientInfo":{"name":"notch-usage","version":"1"}}}
            {"method":"initialized"}
            {"id":2,"method":"account/rateLimits/read","params":null}
            """
            input.fileHandleForWriting.write(Data((transcript + "\n").utf8))
            var pending = Data()
            let deadline = Date().addingTimeInterval(25)
            while Date() < deadline {
                pending.append(collector.drain())
                while let nl = pending.firstIndex(of: 0x0a) {
                    let line = Data(pending[pending.startIndex..<nl])
                    pending = pending.subdata(in: pending.index(after: nl)..<pending.endIndex)
                    guard let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          msg["id"] as? Int == 2
                    else { continue }
                    if msg["error"] != nil { throw ReadError.failed("codex app-server error") }
                    guard let rl = (msg["result"] as? [String: Any])?["rateLimits"] as? [String: Any] else {
                        throw ReadError.failed("no rateLimits in the answer")
                    }
                    return parse(rl)
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            throw ReadError.failed("no answer from codex app-server in 25 s")
        }.value
    }

    static func parse(_ rl: [String: Any]) -> Reading {
        var r = Reading(plan: rl["planType"] as? String)
        for slot in ["primary", "secondary"] {
            guard let w = rl[slot] as? [String: Any] else { continue }
            let mins = (w["windowDurationMins"] as? Double) ?? 0
            let name = mins >= 7 * 24 * 60 ? "week" : mins <= 300 ? "5h" : "\(Int(mins) / 60)h"
            r.windows[name] = ReadingWindow(
                used: (w["usedPercent"] as? Double).map { $0.rounded() },
                resetsAt: (w["resetsAt"] as? Double).map { Date(timeIntervalSince1970: $0) },
                length: windowLength(forKey: name))
        }
        let over = rl["rateLimitReachedType"] as? String
        if let cr = rl["credits"] as? [String: Any],
           cr["hasCredits"] as? Bool == true,
           let bal = cr["balance"] as? Double {
            let balText = NumberFormatter.localizedString(from: NSNumber(value: bal.rounded()), number: .decimal)
            r.note = over != nil ? "over limit, spending credits · balance \(balText)" : "credit balance \(balText)"
        } else if over != nil {
            r.note = "over limit"
        }
        if let plan = r.plan, r.windows.isEmpty == false {
            r.plan = plan
        }
        return r
    }
}
