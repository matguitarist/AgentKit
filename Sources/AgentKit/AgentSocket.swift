import Foundation

/// A Unix domain socket that only this Mac user can open, never a network port. The app listens; the command line
/// connects, sends one JSON line, and reads one JSON line back.
public struct AgentSocket: Sendable {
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
    public static func standardPath(folder: URL, allowsOverrides: Bool = true,
                                    env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if allowsOverrides {
            if let path = env["APP_AGENT_SOCKET"], !path.isEmpty { return path }
            if let store = env["APP_STORE"], !store.isEmpty { return store + ".sock" }
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "agent.sock").path
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw AgentError.invalid("socket path is too long (over 103 bytes): \(path). Set APP_AGENT_SOCKET to a shorter path")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }

    // MARK: App side

    /// Starts listening. `handle` runs on the main actor for each request. Returns false when it couldn't, or when
    /// something already answers on the path (another copy of the app, or this one): its socket is left alone.
    @discardableResult
    public func listen(handle: @escaping @MainActor (Data) -> Data) -> Bool {
        guard var address = try? Self.address(path) else { return false }
        // Only a socket nobody answers on is removed: a file left by a copy that quit.
        guard !Self.answers(&address) else {
            FileHandle.standardError.write(Data("AGENT another copy already listens on \(path)\n".utf8))
            return false
        }
        unlink(path)
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { return false }
        _ = fcntl(server, F_SETFD, FD_CLOEXEC)
        // Made with no permission for anyone else from the start, then set to owner read and write.
        let mask = umask(0o177)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(mask)
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(server, 16) == 0 else {
            FileHandle.standardError.write(Data("AGENT could not listen on \(path): \(String(cString: strerror(errno)))\n".utf8))
            close(server)
            return false
        }
        let box = HandlerBox(handle)
        Thread.detachNewThread {
            while true {
                let client = accept(server, nil, nil)
                guard client >= 0 else { continue }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                Thread.detachNewThread { Self.serve(client, box: box) }
            }
        }
        return true
    }

    /// Something accepts a connection at the address. The probe sends nothing, and the listener ignores it.
    private static func answers(_ address: inout sockaddr_un) -> Bool {
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { return false }
        defer { close(probe) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
    }

    /// The handler crosses to the socket's threads and is only ever called on the main actor.
    private final class HandlerBox: @unchecked Sendable {
        let handle: @MainActor (Data) -> Data
        init(_ handle: @escaping @MainActor (Data) -> Data) { self.handle = handle }
    }

    private static func serve(_ client: Int32, box: HandlerBox) {
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        // Only this user's processes may talk to the app, whatever the socket's mode.
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
            close(client)
            return
        }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let request = readLine(client)
        // A probe from another copy checking whether this one listens: nothing to answer.
        guard !request.isEmpty else {
            close(client)
            return
        }
        let reply = DispatchQueue.main.sync { MainActor.assumeIsolated { box.handle(request) } }
        write(client, reply + Data("\n".utf8))
        close(client)
    }

    // MARK: Command-line side

    /// Sends one request and returns the reply. Starts the app when it is not running, unless `launch` is false.
    public func send(_ request: Data, launch: Bool) throws -> Data {
        if let reply = try? exchange(request) { return reply }
        guard launch else { throw AgentError.unavailable("\(appName) is not running. Open it, or leave out --no-launch") }
        try startApp()
        for _ in 0..<50 {
            Thread.sleep(forTimeInterval: 0.2)
            if let reply = try? exchange(request) { return reply }
        }
        throw AgentError.unavailable("\(appName) did not answer within 10 seconds on \(path)")
    }

    /// One request and its reply, or a throw when nothing listens.
    public func exchange(_ request: Data) throws -> Data {
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        guard client >= 0 else { throw AgentError.unavailable("no socket") }
        defer { close(client) }
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = try Self.address(path)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw AgentError.unavailable("\(appName) is not running") }
        Self.write(client, request + Data("\n".utf8))
        var timeout = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return Self.readLine(client)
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

    // MARK: Bytes

    /// Reads up to a newline at the end of a read, the end of the stream, or 16 MB.
    static func readLine(_ socket: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count < 16 << 20 {
            let count = read(socket, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
            if buffer[count - 1] == UInt8(ascii: "\n") { break }
        }
        return data
    }

    static func write(_ socket: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.write(socket, base + offset, raw.count - offset)
                if sent <= 0 { return }
                offset += sent
            }
        }
    }
}
