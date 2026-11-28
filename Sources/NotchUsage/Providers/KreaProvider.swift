import Foundation
import CryptoKit
import Security
import AppKit

// MARK: - OAuth metadata (discovered at runtime, not hardcoded)

/// Krea's OAuth endpoints, read from the authorization-server metadata.
struct KreaOAuthMetadata {
    var authorizationEndpoint: String
    var tokenEndpoint: String
    var registrationEndpoint: String
    var userinfoEndpoint: String?

    /// The two well-known URLs are the only baked-in endpoints.
    static let metadataURL =
        URL(string: "https://www.krea.ai/.well-known/oauth-authorization-server")!
    static let resourceMetadataURL =
        URL(string: "https://www.krea.ai/.well-known/oauth-protected-resource")!
    static let mcpEndpoint = "https://api.krea.ai/mcp"
    static let scope = "profile email"
    static let preflightModel = "image/krea/krea-3"

    /// Parse an oauth-authorization-server document.
    static func parse(json: [String: Any]) -> KreaOAuthMetadata? {
        guard let auth = json["authorization_endpoint"] as? String,
              let token = json["token_endpoint"] as? String,
              let reg = json["registration_endpoint"] as? String else { return nil }
        return KreaOAuthMetadata(
            authorizationEndpoint: auth, tokenEndpoint: token,
            registrationEndpoint: reg,
            userinfoEndpoint: json["userinfo_endpoint"] as? String)
    }

    static func discover() async throws -> KreaOAuthMetadata {
        let data = try await getJSON(metadataURL.absoluteString, headers: [:])
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let meta = parse(json: json) else {
            throw ReadError.failed("Krea metadata unreadable")
        }
        return meta
    }
}

// MARK: - PKCE (RFC 7636)

/// A fresh base64url verifier (32 random bytes → 43 chars).
func pkceVerifier() -> String {
    base64url(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
}

/// S256 challenge = base64url(sha256(verifier)).
func pkceChallenge(verifier: String) -> String {
    base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
}

func base64url(_ data: Data) -> String {
    Data(data).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

/// Build the authorize URL with every required parameter.
func kreaAuthorizeURL(endpoint: String, clientID: String, redirectURI: String,
                      state: String, challenge: String) -> URL? {
    var c = URLComponents(string: endpoint)
    c?.queryItems = [
        URLQueryItem(name: "response_type", value: "code"),
        URLQueryItem(name: "client_id", value: clientID),
        URLQueryItem(name: "redirect_uri", value: redirectURI),
        URLQueryItem(name: "state", value: state),
        URLQueryItem(name: "code_challenge", value: challenge),
        URLQueryItem(name: "code_challenge_method", value: "S256"),
        URLQueryItem(name: "scope", value: KreaOAuthMetadata.scope),
        URLQueryItem(name: "resource", value: KreaOAuthMetadata.mcpEndpoint),
    ]
    return c?.url
}

// MARK: - our own Keychain item (safe: we wrote it, we may refresh it)

/// Everything the app keeps for a Krea account, in ONE item we own:
/// service "NotchUsage.krea", account = our account UUID.
struct KreaTokens: Codable {
    var clientID: String
    var refreshToken: String
    var accessToken: String
    var expiresAt: Date
}

/// Refresh a minute before the boundary, so a just-expired token never ships.
func tokenNeedsRefresh(expiresAt: Date, now: Date, leeway: TimeInterval = 60) -> Bool {
    expiresAt.timeIntervalSince(now) <= leeway
}

private let kreaKeychainService = "NotchUsage.krea"

func kreaSaveTokens(_ t: KreaTokens, accountID: UUID) throws {
    let data = try JSONEncoder().encode(t)
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kreaKeychainService,
        kSecAttrAccount as String: accountID.uuidString,
    ]
    SecItemDelete(query as CFDictionary)
    var add = query
    add[kSecValueData as String] = data
    let status = SecItemAdd(add as CFDictionary, nil)
    guard status == errSecSuccess else {
        throw ReadError.failed("Keychain save failed (\(status))")
    }
}

func kreaLoadTokens(accountID: UUID) -> KreaTokens? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kreaKeychainService,
        kSecAttrAccount as String: accountID.uuidString,
        kSecReturnData as String: true,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
          let data = item as? Data else { return nil }
    return try? JSONDecoder().decode(KreaTokens.self, from: data)
}

func kreaDeleteTokens(accountID: UUID) {
    SecItemDelete([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kreaKeychainService,
        kSecAttrAccount as String: accountID.uuidString,
    ] as CFDictionary)
}

// MARK: - one-shot loopback listener (POSIX, 127.0.0.1 only)

/// Catches the OAuth redirect once, answers a "close this tab" page, and
/// closes. Bound to loopback only; dies after the first request or 5 min.
final class LoopbackRedirect: @unchecked Sendable {
    private var listenFD: Int32 = -1
    private(set) var port: UInt16 = 0
    private var timedOut = false

    func start() throws {
        listenFD = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw ReadError.failed("socket failed") }
        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0  // any free port
        addr.sin_addr.s_addr = UInt32(0x7F000001).bigEndian  // 127.0.0.1 only
        let bindOK = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOK == 0, listen(listenFD, 1) == 0 else {
            close(listenFD)
            throw ReadError.failed("loopback listen failed")
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFD, $0, &len)
            }
        }
        port = UInt16(bigEndian: bound.sin_port)
    }

    var redirectURI: String { "http://127.0.0.1:\(port)/callback" }

    /// Blocks on a background queue until the first request arrives; returns
    /// the query items of the callback URL. Responds and shuts down.
    func awaitCallback(timeout: TimeInterval = 300) -> [URLQueryItem]? {
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(listenFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let fd = accept(listenFD, nil, nil)
        defer { close(listenFD); listenFD = -1 }
        guard fd >= 0 else { timedOut = true; return nil }
        var buf = [UInt8](repeating: 0, count: 8192)
        let n = read(fd, &buf, buf.count)
        guard n > 0, let request = String(bytes: buf[0..<n], encoding: .utf8) else {
            close(fd); return nil
        }
        let page = """
        HTTP/1.1 200 OK\r
        Content-Type: text/html; charset=utf-8\r
        Connection: close\r
        \r
        <!doctype html><title>NotchUsage</title>
        <body style="background:#111;color:#eee;font-family:sans-serif;
        display:grid;place-items:center;height:100vh">
        <p>Signed in to Krea — you can close this tab.</p></body>
        """
        _ = page.withCString { write(fd, $0, strlen($0)) }
        close(fd)
        // "GET /callback?code=…&state=… HTTP/1.1"
        guard let target = request.split(separator: " ").dropFirst().first,
              let comps = URLComponents(string: "http://127.0.0.1" + target) else {
            return []
        }
        return comps.queryItems ?? []
    }
}

// MARK: - MCP client (Streamable HTTP: JSON or SSE replies)

struct KreaMCP {
    var accessToken: String
    var sessionID: String?

    /// tools/call get_balance — a dedicated read, no job-creation risk.
    static func balanceCall(id: Int) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "method": "tools/call",
         "params": ["name": "get_balance", "arguments": [String: Any]()]]
    }

    /// tools/call generate. Every generate call MUST carry preflight: the
    /// quote is free, a real job costs compute units — enforced here.
    static func generateCall(id: Int, arguments: [String: Any]) -> [String: Any] {
        precondition(arguments["preflight"] as? Bool == true,
                     "Krea generate calls must set preflight: true")
        return ["jsonrpc": "2.0", "id": id, "method": "tools/call",
                "params": ["name": "generate", "arguments": arguments]]
    }

    private func request(_ body: [String: Any]) -> URLRequest {
        var req = URLRequest(url: URL(string: KreaOAuthMetadata.mcpEndpoint)!)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream",
                     forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let s = sessionID { req.setValue(s, forHTTPHeaderField: "Mcp-Session-Id") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    /// A JSON-RPC reply arrives either as one JSON object or as an SSE stream
    /// of "data: {…}" lines; take the last data line's object.
    static func rpcResult(data: Data) -> [String: Any]? {
        func object(_ d: Data) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        }
        if let o = object(data) { return o["result"] as? [String: Any] ?? o }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var result: [String: Any]?
        for line in text.split(separator: "\n") where line.hasPrefix("data:") {
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if let o = object(Data(payload.utf8)) {
                result = o["result"] as? [String: Any] ?? o
            }
        }
        return result
    }

    /// A tools/call tool error (isError: true) as readable text, truncated.
    static func toolError(result: [String: Any]) -> String? {
        guard result["isError"] as? Bool == true else { return nil }
        let text = ((result["content"] as? [[String: Any]])?
            .first?["text"] as? String) ?? "tool error"
        return String(text.prefix(120))
    }

    /// What get_balance returns: units total + the plan's monthly grant.
    struct KreaBalance {
        var total: Double
        var planUnits: Int?
        var planName: String?
        var billingPeriod: String?
    }

    /// Parse a get_balance result: structuredContent, or JSON inside a text
    /// content block.
    static func balance(result: [String: Any]) -> KreaBalance? {
        var sc = result["structuredContent"] as? [String: Any]
        if sc == nil {
            for c in (result["content"] as? [[String: Any]]) ?? []
            where c["type"] as? String == "text" {
                guard let text = c["text"] as? String,
                      let o = try? JSONSerialization.jsonObject(
                        with: Data(text.utf8)) as? [String: Any]
                else { continue }
                sc = o
                break
            }
        }
        guard let sc,
              let cu = sc["compute_units"] as? [String: Any],
              let total = (cu["total"] as? NSNumber)?.doubleValue
                ?? cu["total"] as? Double
        else { return nil }
        let plan = sc["plan"] as? [String: Any]
        return KreaBalance(
            total: total,
            planUnits: (plan?["monthly_compute_units"] as? NSNumber)?.intValue,
            planName: plan?["name"] as? String,
            billingPeriod: plan?["billing_period"] as? String)
    }

    /// Pull available_compute_units out of a tools/call result: either in
    /// structuredContent or as JSON inside a text content block.
    static func availableUnits(result: [String: Any]) -> Double? {
        if let sc = result["structuredContent"] as? [String: Any],
           let u = sc["available_compute_units"] as? Double ?? (sc["available_compute_units"] as? NSNumber)?.doubleValue {
            return u
        }
        for c in (result["content"] as? [[String: Any]]) ?? [] {
            guard c["type"] as? String == "text",
                  let text = c["text"] as? String,
                  let o = try? JSONSerialization.jsonObject(
                    with: Data(text.utf8)) as? [String: Any],
                  let u = o["available_compute_units"] as? Double
                    ?? (o["available_compute_units"] as? NSNumber)?.doubleValue
            else { continue }
            return u
        }
        return nil
    }

    /// initialize → session id → notifications/initialized → get_balance.
    mutating func readAvailableUnits() async throws -> KreaBalance {
        var req = request(["jsonrpc": "2.0", "id": 0, "method": "initialize",
                           "params": [
                            "protocolVersion": "2025-03-26",
                            "capabilities": [String: Any](),
                            "clientInfo": ["name": "NotchUsage", "version": "1.0"],
                           ]])
        let (d0, r0) = try await URLSession.shared.data(for: req)
        guard (r0 as? HTTPURLResponse)?.statusCode == 200 else {
            throw ReadError.http((r0 as? HTTPURLResponse)?.statusCode ?? -1)
        }
        sessionID = (r0 as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Mcp-Session-Id")
        _ = d0
        _ = try? await URLSession.shared.data(for:
            request(["jsonrpc": "2.0", "method": "notifications/initialized"]))
        let call = KreaMCP.balanceCall(id: 1)
        let (d1, r1) = try await URLSession.shared.data(for: request(call))
        let code = (r1 as? HTTPURLResponse)?.statusCode ?? -1
        if code == 401 { throw ReadError.notSignedIn("Krea sign-in expired — delete and add the account again") }
        if code == 429 { throw ReadError.rateLimited }
        guard code == 200, let result = KreaMCP.rpcResult(data: d1) else {
            throw ReadError.failed("Krea balance unreadable (HTTP \(code))")
        }
        if let err = KreaMCP.toolError(result: result) {
            throw ReadError.failed(err)
        }
        guard let balance = KreaMCP.balance(result: result) else {
            throw ReadError.failed("Krea balance unreadable (HTTP \(code))")
        }
        return balance
    }
    // Silence the unused-var warning style — keep req mutable if needed later.
    var _unused: URLRequest? { nil }
}

// MARK: - display math (unit-tested)

/// The next renewal date on day-of-month `day` at or after `now` (days past
/// the month's length roll into the next month).
func kreaNextRenewal(day: Int, now: Date) -> Date {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = .current
    let comps = cal.dateComponents([.year, .month, .day], from: now)
    func candidate(year: Int, month: Int) -> Date {
        cal.date(from: DateComponents(year: year, month: month,
                                      day: min(day, 28)))!
    }
    // Try this month's renewal day first (clamped to the month length).
    var d = comps
    d.day = min(day, cal.range(of: .day, in: .month, for: now)!.count)
    var renewal = cal.date(from: d)!
    if renewal <= now {
        let next = cal.date(byAdding: .month, value: 1, to: now)!
        var n = cal.dateComponents([.year, .month], from: next)
        n.day = min(day, cal.range(of: .day, in: .month, for: next)!.count)
        renewal = cal.date(from: n)!
    }
    _ = candidate(year: 0, month: 0)
    return renewal
}

/// Build the Reading from available units + the optional plan fields.
/// With a plan size: a "month" window (top-ups cap at 100% left; the note
/// shows the real number). Without: a status line and a prompt for Settings.
func kreaReading(available: Double, planUnits: Int?, renewsDay: Int?,
                 now: Date) -> Reading {
    let fmt = NumberFormatter()
    fmt.numberStyle = .decimal
    let unitsText = fmt.string(from: NSNumber(value: available)) ?? "\(Int(available))"
    if let plan = planUnits, plan > 0 {
        let resets = renewsDay.map { kreaNextRenewal(day: $0, now: now) }
        var length: TimeInterval = 30 * 86400
        if let r = resets, let day = renewsDay {
            // Length = the span this renewal covers (prev renewal → next).
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = .current
            let prev = cal.date(byAdding: .month, value: -1, to: r)!
            var pc = cal.dateComponents([.year, .month], from: prev)
            pc.day = min(day, cal.range(of: .day, in: .month, for: prev)!.count)
            let prevRenewal = cal.date(from: pc)!
            length = r.timeIntervalSince(prevRenewal)
        }
        let left = min(100, max(0, available / Double(plan) * 100))
        var note = "plan \(plan) CU/mo"
        if available > Double(plan) {
            note = "\(unitsText) CU left"   // top-up: bar capped, real number here
        }
        return Reading(note: note, windows: [
            "month": ReadingWindow(used: 100 - left, resetsAt: resets,
                                   length: length)])
    }
    return Reading(note: "\(unitsText) CU left · Set your plan size in Settings to see a bar",
                   windows: ["units": ReadingWindow(used: nil,
                                                    status: "\(unitsText) CU left")])
}

// MARK: - the provider

struct KreaProvider: Provider {
    let kind = "krea"
    let displayName = "Krea"

    /// No local files to detect — accounts arrive through the sign-in flow.
    func detect() async throws -> [AccountDraft] { [] }

    func read(account: Account) async throws -> Reading {
        guard var tokens = kreaLoadTokens(accountID: account.id) else {
            throw ReadError.notSignedIn("sign in to Krea again in Settings")
        }
        let now = nowProvider()
        if tokenNeedsRefresh(expiresAt: tokens.expiresAt, now: now) {
            let meta = try await KreaOAuthMetadata.discover()
            tokens = try await refreshKreaTokens(tokens, endpoint: meta.tokenEndpoint)
            try? kreaSaveTokens(tokens, accountID: account.id)
        }
        var client = KreaMCP(accessToken: tokens.accessToken)
        let balance = try await client.readAvailableUnits()
        // Settings overrides the plan size; otherwise the plan's own monthly
        // grant from get_balance fills it in.
        let plan = account.config["kreaPlan"].flatMap(Int.init) ?? balance.planUnits
        let day = account.config["kreaRenewsDay"].flatMap(Int.init)
            .map { min(31, max(1, $0)) }
        var r = kreaReading(available: balance.total, planUnits: plan,
                            renewsDay: day, now: now)
        r.plan = balance.planName
        r.billingPeriod = balance.billingPeriod
        return r
    }
}

// MARK: - token endpoint calls

private func kreaTokenCall(endpoint: String, fields: [String: String]) async throws -> [String: Any] {
    var req = URLRequest(url: URL(string: endpoint)!)
    req.httpMethod = "POST"
    req.timeoutInterval = 20
    req.setValue("application/x-www-form-urlencoded",
                 forHTTPHeaderField: "Content-Type")
    req.httpBody = fields.map { "\($0.key)=\(percentEncode($0.value))" }
        .sorted().joined(separator: "&").data(using: .utf8)
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard (resp as? HTTPURLResponse)?.statusCode == 200,
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw ReadError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
    }
    return json
}

func percentEncode(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters:
        CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))) ?? s
}

func refreshKreaTokens(_ t: KreaTokens, endpoint: String) async throws -> KreaTokens {
    let json = try await kreaTokenCall(endpoint: endpoint, fields: [
        "grant_type": "refresh_token",
        "refresh_token": t.refreshToken,
        "client_id": t.clientID,
    ])
    guard let access = json["access_token"] as? String else {
        throw ReadError.notSignedIn("Krea sign-in expired — delete and add the account again")
    }
    return KreaTokens(
        clientID: t.clientID,
        refreshToken: json["refresh_token"] as? String ?? t.refreshToken,
        accessToken: access,
        expiresAt: Date().addingTimeInterval(json["expires_in"] as? Double ?? 3600))
}

// MARK: - sign-in flow (Add account → Krea)

/// Runs discovery → dynamic registration → browser consent → loopback code →
/// token exchange → account. The Keychain item lands under the new account id.
enum KreaSignIn {
    /// Dynamic client registration (harmless, public clients).
    static func registerClient(endpoint: String, redirectURI: String) async throws -> String {
        var req = URLRequest(url: URL(string: endpoint)!)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "NotchUsage",
            "redirect_uris": [redirectURI],
            "token_endpoint_auth_method": "none",
            "grant_types": ["authorization_code", "refresh_token"],
        ])
        let (data, resp) = try await URLSession.shared.data(for: req)
        // Krea answers 201 Created on success.
        guard (200...299).contains((resp as? HTTPURLResponse)?.statusCode ?? -1),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["client_id"] as? String else {
            throw ReadError.failed("Krea client registration refused (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1))")
        }
        return id
    }

    /// Everything up to the consent screen; returns the authorize URL so the
    /// caller can open it, plus what it needs when the code comes back.
    struct PendingSignIn {
        var listener: LoopbackRedirect
        var metadata: KreaOAuthMetadata
        var clientID: String
        var verifier: String
        var state: String
        var authorizeURL: URL
    }

    static func prepare() async throws -> PendingSignIn {
        let meta = try await KreaOAuthMetadata.discover()
        let listener = LoopbackRedirect()
        try listener.start()
        let clientID = try await registerClient(
            endpoint: meta.registrationEndpoint,
            redirectURI: listener.redirectURI)
        let verifier = pkceVerifier()
        let state = pkceVerifier()
        guard let url = kreaAuthorizeURL(
            endpoint: meta.authorizationEndpoint, clientID: clientID,
            redirectURI: listener.redirectURI, state: state,
            challenge: pkceChallenge(verifier: verifier)) else {
            throw ReadError.failed("bad authorize URL")
        }
        return PendingSignIn(listener: listener, metadata: meta,
                             clientID: clientID, verifier: verifier,
                             state: state, authorizeURL: url)
    }

    /// After consent: exchange the code, label the account, cache the icon.
    static func finish(_ pending: PendingSignIn) async throws -> (Account, KreaTokens) {
        guard let items = await awaitLoopback(pending.listener),
              let code = items.first(where: { $0.name == "code" })?.value,
              items.first(where: { $0.name == "state" })?.value == pending.state
        else { throw ReadError.failed("Krea sign-in cancelled or timed out") }
        let json = try await kreaTokenCall(
            endpoint: pending.metadata.tokenEndpoint, fields: [
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": pending.listener.redirectURI,
                "client_id": pending.clientID,
                "code_verifier": pending.verifier,
            ])
        guard let access = json["access_token"] as? String,
              let refresh = json["refresh_token"] as? String else {
            throw ReadError.failed("Krea token exchange failed")
        }
        let tokens = KreaTokens(
            clientID: pending.clientID, refreshToken: refresh,
            accessToken: access,
            expiresAt: Date().addingTimeInterval(json["expires_in"] as? Double ?? 3600))
        // Label: userinfo email if the endpoint answers, else "Krea".
        var label = "Krea"
        if let ui = pending.metadata.userinfoEndpoint,
           let data = try? await getJSON(ui, headers: [
            "Authorization": "Bearer \(access)"]),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let email = json["email"] as? String {
            label = email
        }
        let account = Account(provider: "krea", label: label, order: Int.max)
        return (account, tokens)
    }

    private static func awaitLoopback(_ l: LoopbackRedirect) async -> [URLQueryItem]? {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async { cont.resume(returning: l.awaitCallback()) }
        }
    }
}

/// Fetch Krea's icon once at sign-in → Application Support/NotchUsage/icons/.
enum KreaIcon {
    static func fetchAndCache() async {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("NotchUsage/icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("krea.png")
        for url in ["https://www.krea.ai/apple-touch-icon.png",
                    "https://www.krea.ai/favicon.ico"] {
            if let (data, resp) = try? await URLSession.shared.data(from: URL(string: url)!),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               NSImage(data: data) != nil {
                try? data.write(to: dest)
                return
            }
        }
    }
}

// MARK: - --krea-debug (hidden): schema + raw response for troubleshooting

/// Redacts anything that could be a credential before printing.
private func kreaRedact(_ text: String) -> String {
    var out = text
    for pat in ["eyJ[A-Za-z0-9_\\-]+\\.[A-Za-z0-9_\\-]+\\.[A-Za-z0-9_\\-]+",
                "(?i)bearer\\s+[A-Za-z0-9_\\-\\.=]+",
                #"(?i)mcp-session-id[\"\s:]+[A-Za-z0-9_\-\.=]+"#,
                "[A-Za-z0-9_\\-]{40,}"] {
        if let re = try? NSRegularExpression(pattern: pat) {
            out = re.stringByReplacingMatches(
                in: out, range: NSRange(out.startIndex..., in: out),
                withTemplate: "<redacted>")
        }
    }
    return out
}

/// Runs initialize + tools/list + the reader's preflight call against the
/// stored account's own tokens, printing the schema and the raw reply.
@MainActor
func kreaDebug(store: Store) async -> Int32 {
    guard let account = store.accounts.first(where: { $0.provider == "krea" }) else {
        print("KREA-DEBUG no krea account")
        return 1
    }
    guard var tokens = kreaLoadTokens(accountID: account.id) else {
        print("KREA-DEBUG no tokens for account")
        return 1
    }
    do {
        if tokenNeedsRefresh(expiresAt: tokens.expiresAt, now: Date()) {
            let meta = try await KreaOAuthMetadata.discover()
            tokens = try await refreshKreaTokens(tokens, endpoint: meta.tokenEndpoint)
            try? kreaSaveTokens(tokens, accountID: account.id)
            print("KREA-DEBUG token refreshed")
        } else {
            print("KREA-DEBUG token still valid")
        }
        var client = KreaMCP(accessToken: tokens.accessToken)
        // raw request helper so we can see the wire bytes verbatim
        func raw(_ body: [String: Any], sessionID: String? = nil)
                async throws -> (Data, HTTPURLResponse) {
            var req = URLRequest(url: URL(string: KreaOAuthMetadata.mcpEndpoint)!)
            req.httpMethod = "POST"
            req.timeoutInterval = 25
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json, text/event-stream",
                         forHTTPHeaderField: "Accept")
            req.setValue("Bearer \(tokens.accessToken)",
                         forHTTPHeaderField: "Authorization")
            if let s = sessionID {
                req.setValue(s, forHTTPHeaderField: "Mcp-Session-Id")
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (d, r) = try await URLSession.shared.data(for: req)
            return (d, r as! HTTPURLResponse)
        }
        let (d0, r0) = try await raw([
            "jsonrpc": "2.0", "id": 0, "method": "initialize",
            "params": ["protocolVersion": "2025-03-26",
                       "capabilities": [String: Any](),
                       "clientInfo": ["name": "NotchUsage", "version": "1.0"]]])
        print("KREA-DEBUG initialize HTTP \(r0.statusCode) ct=\(r0.value(forHTTPHeaderField: "Content-Type") ?? "?")")
        let sid = r0.value(forHTTPHeaderField: "Mcp-Session-Id")
        _ = try? await raw(["jsonrpc": "2.0", "method": "notifications/initialized"],
                           sessionID: sid)
        // tools/list -> the generate inputSchema
        let (d1, r1) = try await raw([
            "jsonrpc": "2.0", "id": 1, "method": "tools/list"], sessionID: sid)
        print("KREA-DEBUG tools/list HTTP \(r1.statusCode)")
        let list = KreaMCP.rpcResult(data: d1)
        if let tools = list?["tools"] as? [[String: Any]] {
            for t in tools {
                let name = t["name"] as? String ?? "?"
                if ["generate", "generate_image", "get_balance",
                    "show_plans_and_packs"].contains(name),
                   let schema = t["inputSchema"],
                   let js = try? JSONSerialization.data(
                    withJSONObject: schema, options: .prettyPrinted),
                   let text = String(data: js, encoding: .utf8) {
                    print("KREA-DEBUG \(name) inputSchema:")
                    print(kreaRedact(text))
                } else {
                    print("KREA-DEBUG tool: \(name)")
                }
            }
        } else {
            print("KREA-DEBUG tools/list unparsed, body:")
            print(kreaRedact(String(data: d1, encoding: .utf8) ?? "<binary>"))
        }
        // the reader's preflight call, verbatim
        let call = KreaMCP.generateCall(id: 2, arguments: [
            "preflight": true, "model": KreaOAuthMetadata.preflightModel])
        let (d2, r2) = try await raw(call, sessionID: sid)
        print("KREA-DEBUG preflight HTTP \(r2.statusCode) ct=\(r2.value(forHTTPHeaderField: "Content-Type") ?? "?")")
        print(kreaRedact(String(data: d2, encoding: .utf8) ?? "<binary>"))
        // get_balance is a read — safe to call verbatim.
        let (d3, r3) = try await raw([
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": ["name": "get_balance",
                       "arguments": [String: Any]()]], sessionID: sid)
        print("KREA-DEBUG get_balance HTTP \(r3.statusCode)")
        print(kreaRedact(String(data: d3, encoding: .utf8) ?? "<binary>"))
        // end-to-end: the same path a refresh takes
        do {
            let reading = try await KreaProvider().read(account: account)
            print("KREA-DEBUG read() note=\(reading.note ?? "nil") plan=\(reading.plan ?? "nil") windows=\(reading.windows.keys.sorted())")
        } catch {
            print("KREA-DEBUG read() threw: \(error.localizedDescription)")
        }
        return 0
    } catch {
        print("KREA-DEBUG error: \(error.localizedDescription)")
        return 1
    }
}
