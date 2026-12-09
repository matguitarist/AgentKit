import Foundation

/// A Unix domain socket that only this Mac user can open, never a network port. The app listens; the command line
/// connects, sends one JSON line, and reads one JSON line back.
public struct AgentSocket: Sendable {
    /// How long the command line waits for an answer when neither the command nor the app says otherwise: 30 s.
    public static let defaultTimeout: TimeInterval = 30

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
        listen(handle: handle, accept: { server in
            let client = Darwin.accept(server, nil, nil)
            return (client, client < 0 ? errno : 0)
        })
    }

    /// `listen` with the accept call given, for tests: it returns the client, or -1 and errno.
    func listen(handle: @escaping @MainActor (Data) -> Data,
                accept: @escaping @Sendable (Int32) -> (client: Int32, error: Int32)) -> Bool {
        guard var address = try? Self.address(path) else { return false }
        // Only a socket nobody answers on is removed: a file left by a copy that quit.
        guard !Self.answers(&address) else {
            FileHandle.standardError.write(Data("AGENT something already listens on \(path): this app or another copy\n".utf8))
            return false
        }
        unlink(path)
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { return false }
        _ = fcntl(server, F_SETFD, FD_CLOEXEC)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        // Owner read and write before listen: until listen nobody can connect, whatever the mode, so the umask (shared
        // by every thread of the app) is never touched.
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(server, 16) == 0 else {
            let error = errno
            FileHandle.standardError.write(Data("AGENT could not listen on \(path): \(String(cString: strerror(error)))\n".utf8))
            close(server)
            if bound == 0 { unlink(path) }
            return false
        }
        // Not blocking, so an accept after poll never waits on a client that went away.
        _ = fcntl(server, F_SETFL, fcntl(server, F_GETFL) | O_NONBLOCK)
        var wake: [Int32] = [0, 0]
        guard pipe(&wake) == 0 else {
            close(server)
            unlink(path)
            return false
        }
        var status = stat()
        let inode = stat(path, &status) == 0 ? status.st_ino : 0
        let listener = Listener(path: path, server: server, wake: (wake[0], wake[1]), inode: inode, accept: accept)
        Listener.registry.set(listener, for: path)
        let box = HandlerBox(handle)
        Thread.detachNewThread { listener.run(box: box) }
        return true
    }

    /// Stops this app's listener on the path: its thread ends and the socket file is removed, unless another copy
    /// has put its own there since. Returns false when this app wasn't listening on the path.
    @discardableResult
    public func stopListening() -> Bool {
        guard let listener = Listener.registry.remove(path) else { return false }
        listener.stop()
        return true
    }

    /// How many accept threads this app runs on the path: 0 or 1. For tests.
    static func listenerThreads(_ path: String) -> Int {
        Listener.registry.get(path)?.isRunning == true ? 1 : 0
    }

    /// One listening socket and its accept thread.
    final class Listener: @unchecked Sendable {
        static let registry = Registry()

        final class Registry: @unchecked Sendable {
            private let lock = NSLock()
            private var listeners: [String: Listener] = [:]
            func set(_ listener: Listener, for path: String) { lock.withLock { listeners[path] = listener } }
            func get(_ path: String) -> Listener? { lock.withLock { listeners[path] } }
            func remove(_ path: String) -> Listener? { lock.withLock { listeners.removeValue(forKey: path) } }
        }

        let path: String
        private let server: Int32
        private let wake: (read: Int32, write: Int32)
        private let inode: ino_t
        private let accept: @Sendable (Int32) -> (client: Int32, error: Int32)
        private let lock = NSLock()
        private var stopping = false
        private var running = true
        private let finished = DispatchSemaphore(value: 0)

        init(path: String, server: Int32, wake: (Int32, Int32), inode: ino_t,
             accept: @escaping @Sendable (Int32) -> (client: Int32, error: Int32)) {
            self.path = path
            self.server = server
            self.wake = wake
            self.inode = inode
            self.accept = accept
        }

        var isRunning: Bool { lock.withLock { running } }
        private var isStopping: Bool { lock.withLock { stopping } }

        /// The accept loop. Waits in poll for a client or a stop, backs off while accept keeps failing for lack of
        /// resources (out of file descriptors), and ends on an error that won't pass.
        func run(box: HandlerBox) {
            var delay: TimeInterval = 0
            while !isStopping {
                if delay > 0 {
                    // Wait out the back-off, still woken by stop.
                    var fds = [pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0)]
                    _ = poll(&fds, 1, Int32(delay * 1000))
                    if isStopping { break }
                }
                var fds = [pollfd(fd: server, events: Int16(POLLIN), revents: 0),
                           pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0)]
                let ready = poll(&fds, 2, -1)
                if isStopping { break }
                if ready < 0 {
                    if errno == EINTR { continue }
                    Self.log("AGENT stopped listening on \(path): poll: \(String(cString: strerror(errno)))")
                    break
                }
                if fds[0].revents & Int16(POLLNVAL | POLLERR) != 0 {
                    Self.log("AGENT stopped listening on \(path): the socket closed")
                    break
                }
                let (client, error) = accept(server)
                if client >= 0 {
                    delay = 0
                    _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                    _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
                    Thread.detachNewThread { AgentSocket.serve(client, box: box) }
                    continue
                }
                switch error {
                case EINTR, ECONNABORTED, EAGAIN:
                    continue
                case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                    if delay == 0 { Self.log("AGENT accept on \(path) failed: \(String(cString: strerror(error))). Retrying") }
                    delay = min(max(delay * 2, 0.05), 2)
                default:
                    Self.log("AGENT stopped listening on \(path): accept: \(String(cString: strerror(error)))")
                    lock.withLock { stopping = true }
                }
            }
            close(server)
            close(wake.read)
            lock.withLock {
                running = false
                close(wake.write)
            }
            finished.signal()
        }

        /// Wakes the loop, waits for its thread to end, and removes the socket file if it is still this one.
        func stop() {
            let wasRunning = lock.withLock {
                guard running else { return false }
                if !stopping {
                    stopping = true
                    var byte: UInt8 = 1
                    _ = Darwin.write(wake.write, &byte, 1)
                }
                return true
            }
            if wasRunning { _ = finished.wait(timeout: .now() + 5) }
            var status = stat()
            if stat(path, &status) == 0, status.st_ino == inode { unlink(path) }
        }

        private static func log(_ line: String) {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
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
    final class HandlerBox: @unchecked Sendable {
        let handle: @MainActor (Data) -> Data
        init(_ handle: @escaping @MainActor (Data) -> Data) { self.handle = handle }
    }

    static func serve(_ client: Int32, box: HandlerBox) {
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
    /// Any other error (a path too long, a socket the system won't make) is thrown as it is, without opening the app.
    /// `timeout` is how long to wait for the answer once the app has the request (0: as long as it takes); a
    /// slower answer throws a `timeout` error.
    public func send(_ request: Data, launch: Bool, timeout: TimeInterval = AgentSocket.defaultTimeout) throws -> Data {
        if let reply = try exchangeIfListening(request, timeout: timeout) { return reply }
        guard launch else { throw AgentError.unavailable("\(appName) is not running. Open it, or leave out --no-launch") }
        try startApp()
        for _ in 0..<50 {
            Thread.sleep(forTimeInterval: 0.2)
            if let reply = try exchangeIfListening(request, timeout: timeout) { return reply }
        }
        throw AgentError.unavailable("\(appName) did not answer within 10 seconds on \(path)")
    }

    /// The reply, or nil when nothing listens; other errors are thrown.
    private func exchangeIfListening(_ request: Data, timeout: TimeInterval) throws -> Data? {
        do {
            return try exchange(request, timeout: timeout)
        } catch let error as AgentError where error.code == "app_unavailable" {
            return nil
        }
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
        Self.write(client, request + Data("\n".utf8))
        if timeout > 0, timeout.isFinite {
            var limit = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - timeout.rounded(.down)) * 1_000_000))
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        }
        let (reply, timedOut) = Self.readReply(client)
        if timedOut {
            throw AgentError.timedOut("\(appName) did not answer within \(timeout == timeout.rounded() ? String(Int(timeout)) : String(timeout)) seconds. It may still finish the command: "
                + "check before running it again")
        }
        return reply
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
        readReply(socket).data
    }

    /// `readLine`, and whether it stopped because the receive timeout passed before the newline.
    static func readReply(_ socket: Int32) -> (data: Data, timedOut: Bool) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while data.count < 16 << 20 {
            let count = read(socket, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            // SO_RCVTIMEO passed with no newline yet.
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return (data, true) }
            if count <= 0 { break }
            data.append(buffer, count: count)
            if buffer[count - 1] == UInt8(ascii: "\n") { break }
        }
        return (data, false)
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
