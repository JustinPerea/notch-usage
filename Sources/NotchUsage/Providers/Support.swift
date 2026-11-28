import CryptoKit
import Foundation

/// GUI apps don't inherit the shell PATH, so external CLIs are resolved once
/// through a login shell and cached.
enum Binaries {
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String?] = [:]
        func get(_ name: String) -> String?? {
            lock.lock(); defer { lock.unlock() }
            return map[name]
        }
        func set(_ name: String, _ value: String?) {
            lock.lock(); map[name] = value; lock.unlock()
        }
    }
    private static let cache = Cache()

    static func find(_ name: String) -> String? {
        if let hit = cache.get(name) { return hit }
        guard let p = try? runSync("/bin/zsh", ["-lc", "command -v \(name)"], timeout: 10),
              p.code == 0, let path = p.stdout.split(separator: "\n").last.map(String.init),
              !path.isEmpty
        else { cache.set(name, nil); return nil }
        cache.set(name, path)
        return path
    }

    /// Test seam.
    static func inject(_ name: String, path: String?) { cache.set(name, path) }
}

struct CmdResult {
    var stdout: String
    var stderr: String
    var code: Int32
}

/// Synchronous subprocess helper (callers hop off the main actor themselves).
func runSync(_ exec: String, _ args: [String], cwd: String? = nil, timeout: TimeInterval = 30,
             stdinData: Data? = nil) throws -> CmdResult {
    let p = Process()
    p.executableURL = URL(filePath: exec)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = URL(filePath: cwd) }
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    if let stdinData {
        let input = Pipe()
        p.standardInput = input
        try p.run()
        input.fileHandleForWriting.write(stdinData)
        try? input.fileHandleForWriting.close()
    } else {
        try p.run()
    }
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
    }
    if p.isRunning {
        p.terminate()
        throw ReadError.failed("timed out")
    }
    return CmdResult(
        stdout: String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
        stderr: String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
        code: p.terminationStatus)
}

func runAsync(_ exec: String, _ args: [String], cwd: String? = nil, timeout: TimeInterval = 30,
              stdinData: Data? = nil) async throws -> CmdResult {
    try await Task.detached(priority: .utility) {
        try runSync(exec, args, cwd: cwd, timeout: timeout, stdinData: stdinData)
    }.value
}

/// First 8 hex chars of sha256 — the suffix Claude Code puts on Keychain
/// service names for non-default config dirs.
func keychainServiceSuffix(_ absPath: String) -> String {
    Array(SHA256.hash(data: Data(absPath.utf8)).map { String(format: "%02x", $0) }.prefix(4)).joined()
}

func claudeKeychainService(configDir: String,
                           home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
    let abs = (configDir as NSString).standardizingPath
    return abs == home + "/.claude"
        ? "Claude Code-credentials"
        : "Claude Code-credentials-" + keychainServiceSuffix(abs)
}

/// Read a Keychain item's secret through /usr/bin/security — Claude Code writes
/// its items with that tool, so its ACL allows the read without a prompt.
/// Never SecItemCopyMatching on another app's item (it prompts).
func keychainRead(service: String) -> String? {
    guard let r = try? runSync("/usr/bin/security", ["find-generic-password", "-s", service, "-w"], timeout: 10),
          r.code == 0 else { return nil }
    return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
}

func keychainExists(service: String) -> Bool {
    (try? runSync("/usr/bin/security", ["find-generic-password", "-s", service], timeout: 10))?.code == 0
}

/// GET JSON from a provider's own endpoint. Returns raw Data; each provider has
/// a `parse` so fixtures and network go through the same path.
func getJSON(_ url: String, headers: [String: String], timeout: TimeInterval = 20) async throws -> Data {
    var req = URLRequest(url: URL(string: url)!)
    req.timeoutInterval = timeout
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    let (data, resp) = try await URLSession.shared.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
    guard code == 200 else {
        if code == 401 { throw ReadError.http(401) }
        if code == 429 { throw ReadError.rateLimited }
        throw ReadError.http(code)
    }
    return data
}

func postJSON(_ url: String, headers: [String: String], body: Data,
              timeout: TimeInterval = 20) async throws -> Data {
    var req = URLRequest(url: URL(string: url)!)
    req.httpMethod = "POST"
    req.httpBody = body
    req.timeoutInterval = timeout
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    let (data, resp) = try await URLSession.shared.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
    guard code == 200 else { throw ReadError.http(code) }
    return data
}

func isoDate(_ s: String?) -> Date? {
    guard let s else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}
