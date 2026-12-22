import Foundation

/// A Unix domain socket that only this Mac user can open, never a network port. The app listens; the command line
/// connects, sends one JSON line, and reads one JSON line back.
public struct AgentSocket: Sendable {
    /// How long the command line waits for an answer when neither the command nor the app says otherwise: 30 s.
    public static let defaultTimeout: TimeInterval = 30
    /// Maximum size of a single newline-framed JSON message (16 MB).
    static let maxMessageBytes = 16 << 20
    /// Maximum UTF-8 byte count for a Unix domain socket path on macOS (103 bytes, leaving room for NUL).
    static let maxPathBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    /// Where the socket lives. A path holds at most 103 bytes.
    public var path: String
    /// The app's name in messages.
    public var appName: String
    /// A test run (`APP_STORE` set) may start its own copy of the app with these variables passed on. Off for a
    /// Release build that must ignore test switches.
    public var allowsTestCopies: Bool
    /// The variables passed to a copy started for a test run.
    public var testEnvironment: [String]
    /// Arguments added when starting a test copy.
    public var testArguments: [String]

    public init(path: String, appName: String, allowsTestCopies: Bool = true,
                testEnvironment: [String] = ["APP_STORE", "APP_AGENT_SOCKET"],
                testArguments: [String] = ["-ApplePersistenceIgnoreState", "YES", "-AppleLanguages", "(en)"]) {
        self.path = path
        self.appName = appName
        self.allowsTestCopies = allowsTestCopies
        self.testEnvironment = testEnvironment
        self.testArguments = testArguments
    }

    /// The usual place: `APP_AGENT_SOCKET`, else `<APP_STORE>.sock` in a test run, else `agent.sock` in the given
    /// folder (created). Pass `allowsOverrides: false` in a Release build, so test switches can't move it.
    /// Falls back to a deterministic short path if the computed path exceeds the 103-byte Unix socket limit.
    public static func standardPath(folder: URL, allowsOverrides: Bool = true,
                                    env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let candidate: String
        if allowsOverrides, let path = env["APP_AGENT_SOCKET"], !path.isEmpty {
            candidate = path
        } else if allowsOverrides, let store = env["APP_STORE"], !store.isEmpty {
            candidate = store + ".sock"
        } else {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            candidate = folder.appending(path: "agent.sock").path
        }
        if candidate.utf8.count <= maxPathBytes { return candidate }
        let hash = StableHash.hex(candidate, length: 16)
        let tempCandidate = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "ak-\(hash).sock").path
        if tempCandidate.utf8.count <= maxPathBytes { return tempCandidate }
        return "/tmp/ak-\(getuid())-\(hash).sock"
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw AgentError.invalid("socket path is too long (over \(maxPathBytes) bytes): \(path). Set APP_AGENT_SOCKET to a shorter path")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }

    // MARK: Command-line side

    /// Sends one request and returns the reply. Starts the app when it is not running, unless `launch` is false.
    /// Any other error (a path too long, a socket the system won't make) is thrown as it is, without opening the app.
    /// `timeout` is how long to wait for the answer once the app has the request (0: as long as it takes); a
    /// slower answer throws a `timeout` error.
    public func send(_ request: Data, launch: Bool, timeout: TimeInterval = AgentSocket.defaultTimeout) throws -> Data {
        try send(request, launch: launch, timeout: timeout, retryInterval: 0.2, maxRetries: 50) {
            try startApp()
        }
    }

    /// Testable `send` with configurable retry schedule and launcher hook.
    func send(_ request: Data, launch: Bool, timeout: TimeInterval = AgentSocket.defaultTimeout,
              retryInterval: TimeInterval, maxRetries: Int, starter: () throws -> Void) throws -> Data {
        var lastStartingReply: Data?
        switch try tryExchange(request, timeout: timeout) {
        case .reply(let reply):
            return reply
        case .starting(let reply):
            guard launch else { return reply }
            lastStartingReply = reply
        case .notListening:
            guard launch else {
                throw AgentError.unavailable("\(appName) is not running. Open it, or leave out --no-launch")
            }
            try starter()
        }
        for _ in 0..<maxRetries {
            Thread.sleep(forTimeInterval: retryInterval)
            switch try tryExchange(request, timeout: timeout) {
            case .reply(let reply):
                return reply
            case .starting(let reply):
                lastStartingReply = reply
            case .notListening:
                break
            }
        }
        if let lastStartingReply { return lastStartingReply }
        throw AgentError.unavailable("\(appName) did not answer within 10 seconds on \(path)")
    }

    private enum ExchangeAttempt {
        case reply(Data)
        case starting(Data)
        case notListening
    }

    private func tryExchange(_ request: Data, timeout: TimeInterval) throws -> ExchangeAttempt {
        do {
            let reply = try exchange(request, timeout: timeout)
            if Self.isAppUnavailableReply(reply) { return .starting(reply) }
            return .reply(reply)
        } catch let error as AgentError where error.code == "app_unavailable" {
            return .notListening
        }
    }

    static func isAppUnavailableReply(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
              object["ok"] as? Bool == false,
              let error = object["error"] as? JSONObject,
              error["code"] as? String == "app_unavailable" else {
            return false
        }
        return true
    }

    /// One request and its reply. Throws `app_unavailable` when nothing listens, `timeout` when the answer takes
    /// longer than `timeout` seconds (0: no limit), `invalid` for anything else.
    public func exchange(_ request: Data, timeout: TimeInterval = AgentSocket.defaultTimeout) throws -> Data {
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        guard client >= 0 else { throw AgentError.invalid("could not make a socket: \(String(cString: strerror(errno)))") }
        defer { close(client) }
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = try Self.address(path)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            let error = errno
            // No file, or a file nobody listens on: the app isn't running. Anything else is a real problem.
            guard error == ENOENT || error == ECONNREFUSED else {
                throw AgentError.invalid("could not connect to \(path): \(String(cString: strerror(error)))")
            }
            throw AgentError.unavailable("\(appName) is not running")
        }
        var sendLimit = (timeout > 0 && timeout.isFinite) ? Self.makeTimeval(timeout) : timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &sendLimit, socklen_t(MemoryLayout<timeval>.size))
        let writeOutcome = Self.write(client, request + Data("\n".utf8))
        if !writeOutcome.ok {
            if writeOutcome.error == EAGAIN || writeOutcome.error == EWOULDBLOCK {
                throw AgentError.timedOut("\(appName) did not accept the request within \(Self.formatTimeout(timeout)) seconds")
            }
            throw AgentError.invalid("could not send request to \(appName): \(String(cString: strerror(writeOutcome.error)))")
        }
        switch Self.readReply(client, timeout: timeout) {
        case .message(let reply):
            return reply
        case .timedOut:
            throw AgentError.timedOut("\(appName) did not answer within \(Self.formatTimeout(timeout)) seconds. It may still finish the command: "
                + "check before running it again")
        case .tooLarge:
            throw AgentError.invalid("\(appName) reply exceeded the \(Self.maxMessageBytes / (1 << 20)) MB limit")
        }
    }

    private static func formatTimeout(_ timeout: TimeInterval) -> String {
        timeout == timeout.rounded() ? String(Int(timeout)) : String(timeout)
    }

    /// How the app is opened when the command line finds it closed: in the background, and only a test run may
    /// open a second copy, with its variables, so it never starts on the real data.
    public func openArguments(bundle: String, env: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        guard allowsTestCopies else { return ["-g", bundle] }
        var arguments = ["-g", bundle]
        for key in testEnvironment {
            if let value = env[key] { arguments += ["--env", "\(key)=\(value)"] }
        }
        if let store = env["APP_STORE"], !store.isEmpty {
            arguments.insert("-n", at: 1)
            if !testArguments.isEmpty { arguments += ["--args"] + testArguments }
        }
        return arguments
    }

    private func startApp() throws {
        let process = Process()
        if let bundle = AgentBinary.bundle {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = openArguments(bundle: bundle.path)
        } else {
            process.executableURL = AgentBinary.url
            process.arguments = []
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw AgentError.unavailable("could not start \(appName): \(error.localizedDescription)") }
    }

    // MARK: Framing & timeouts

    enum ReadResult: Equatable {
        case message(Data)
        case timedOut
        case tooLarge
    }

    /// Converts a positive timeout in seconds to a POSIX `timeval`, clamping sub-microsecond positive values to 1 µs
    /// so `setsockopt` never treats them as an infinite timeout (`{0, 0}`).
    static func makeTimeval(_ seconds: TimeInterval) -> timeval {
        guard seconds > 0, seconds.isFinite else { return timeval(tv_sec: 0, tv_usec: 0) }
        let clamped = min(seconds, 86_400 * 365)
        let whole = Int(clamped.rounded(.down))
        var micros = Int32(((clamped - clamped.rounded(.down)) * 1_000_000).rounded(.down))
        if whole == 0, micros < 1 { micros = 1 }
        if micros >= 1_000_000 { return timeval(tv_sec: whole + 1, tv_usec: 0) }
        return timeval(tv_sec: whole, tv_usec: micros)
    }

    /// Reads up to the first `\n` (ignoring any trailing bytes after it), EOF, an overall wall-clock deadline,
    /// or `maxBytes` (16 MB by default).
    static func readReply(_ socket: Int32, timeout: TimeInterval = 0,
                          maxBytes: Int = AgentSocket.maxMessageBytes) -> ReadResult {
        let hasTimeout = timeout > 0 && timeout.isFinite
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant? = hasTimeout ? clock.now.advanced(by: .seconds(timeout)) : nil
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            if let deadline {
                let remaining = clock.now.duration(to: deadline)
                let remainingSeconds = Double(remaining.components.seconds)
                    + Double(remaining.components.attoseconds) / 1e18
                if remainingSeconds <= 0 { return .timedOut }
                var tv = makeTimeval(remainingSeconds)
                setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            }
            let count = read(socket, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return .timedOut }
            if count <= 0 { return .message(data) }
            if let newline = buffer[0..<count].firstIndex(of: UInt8(ascii: "\n")) {
                let length = newline + 1
                if data.count + length > maxBytes { return .tooLarge }
                data.append(buffer, count: length)
                return .message(data)
            }
            if data.count + count > maxBytes { return .tooLarge }
            data.append(buffer, count: count)
        }
    }

    /// Writes all bytes, retrying on `EINTR` and reporting any error.
    @discardableResult
    static func write(_ socket: Int32, _ data: Data) -> (ok: Bool, error: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return (true, 0) }
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.write(socket, base + offset, raw.count - offset)
                if sent < 0 {
                    if errno == EINTR { continue }
                    return (false, errno)
                }
                if sent == 0 { return (false, EPIPE) }
                offset += sent
            }
            return (true, 0)
        }
    }
}
