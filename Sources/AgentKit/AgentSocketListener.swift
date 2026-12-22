import Foundation

/// App-side Unix domain socket listener and bounded concurrent request worker pool.
extension AgentSocket {
    private static let maxConcurrentClients = 16
    private static let clientQueue = DispatchQueue(label: "AgentKit.socket.clients", qos: .userInitiated, attributes: .concurrent)
    private static let clientSlots = DispatchSemaphore(value: maxConcurrentClients)

    /// Starts listening. `handle` runs on the main actor for each request. Returns false when it couldn't, or when
    /// something already answers on the path (another copy of the app, or this one): its socket is left alone.
    @discardableResult
    public func listen(handle: @escaping @MainActor (Data) -> Data) -> Bool {
        listen(box: HandlerBox(handle), accept: Self.defaultAccept)
    }

    /// Starts listening with an async main-actor handler so long-running commands can `await` without blocking the UI.
    @discardableResult
    public func listenAsync(handle: @escaping @MainActor (Data) async -> Data) -> Bool {
        listen(box: HandlerBox(async: handle), accept: Self.defaultAccept)
    }

    /// `listen` with the accept call given, for tests: it returns the client, or -1 and errno.
    func listen(handle: @escaping @MainActor (Data) -> Data,
                accept: @escaping @Sendable (Int32) -> (client: Int32, error: Int32)) -> Bool {
        listen(box: HandlerBox(handle), accept: accept)
    }

    private static let defaultAccept: @Sendable (Int32) -> (client: Int32, error: Int32) = { server in
        let client = Darwin.accept(server, nil, nil)
        return (client, client < 0 ? errno : 0)
    }

    private func listen(box: HandlerBox,
                        accept: @escaping @Sendable (Int32) -> (client: Int32, error: Int32)) -> Bool {
        guard var address = try? Self.address(path) else { return false }
        return Listener.registry.withListenLock {
            // If this process already holds a live listener on this path, leave it alone; clean up any dead one.
            if let existing = Listener.registry.get(path) {
                if existing.isRunning {
                    FileHandle.standardError.write(Data("AGENT something already listens on \(path): this app or another copy\n".utf8))
                    return false
                }
                _ = Listener.registry.remove(path)
                existing.stop()
            }

            let server = socket(AF_UNIX, SOCK_STREAM, 0)
            guard server >= 0 else { return false }
            _ = fcntl(server, F_SETFD, FD_CLOEXEC)

            var bound = Self.bindSocket(server, address: &address)
            if bound != 0, errno == EADDRINUSE {
                // Only remove a stale socket nobody answers on; re-check inode to guard against TOCTOU clobbering.
                var before = stat()
                let hadStat = stat(path, &before) == 0
                if Self.answers(&address) {
                    FileHandle.standardError.write(Data("AGENT something already listens on \(path): this app or another copy\n".utf8))
                    close(server)
                    return false
                }
                var after = stat()
                if hadStat, stat(path, &after) == 0, after.st_ino != before.st_ino {
                    // File was replaced concurrently; check once more before touching it.
                    if Self.answers(&address) {
                        FileHandle.standardError.write(Data("AGENT something already listens on \(path): this app or another copy\n".utf8))
                        close(server)
                        return false
                    }
                }
                unlink(path)
                bound = Self.bindSocket(server, address: &address)
            }

            // Owner read and write before listen: until listen nobody can connect, whatever the mode, so the umask
            // (shared by every thread of the app) is never touched.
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
            _ = fcntl(wake[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(wake[1], F_SETFD, FD_CLOEXEC)

            var status = stat()
            let inode = stat(path, &status) == 0 ? status.st_ino : 0
            let listener = Listener(path: path, server: server, wake: (wake[0], wake[1]), inode: inode, accept: accept)
            if let replaced = Listener.registry.replace(listener, for: path) {
                replaced.stop()
            }
            Thread.detachNewThread { listener.run(box: box) }
            return true
        }
    }

    private static func bindSocket(_ server: Int32, address: inout sockaddr_un) -> Int32 {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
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
            private let listenLock = NSLock()
            private var listeners: [String: Listener] = [:]

            func withListenLock<T>(_ body: () -> T) -> T {
                listenLock.withLock(body)
            }

            func replace(_ listener: Listener, for path: String) -> Listener? {
                lock.withLock {
                    let old = listeners[path]
                    listeners[path] = listener
                    return old
                }
            }

            func get(_ path: String) -> Listener? { lock.withLock { listeners[path] } }
            func remove(_ path: String) -> Listener? { lock.withLock { listeners.removeValue(forKey: path) } }

            func removeIfSame(_ listener: Listener, for path: String) {
                lock.withLock {
                    if listeners[path] === listener {
                        listeners.removeValue(forKey: path)
                    }
                }
            }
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
        /// resources (out of file descriptors), and ends cleanly on fatal errors.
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
                    // Acquire a bounded worker slot without blocking shutdown.
                    var acquired = false
                    while !isStopping {
                        if AgentSocket.clientSlots.wait(timeout: .now() + 0.05) == .success {
                            acquired = true
                            break
                        }
                    }
                    guard acquired else {
                        close(client)
                        break
                    }
                    AgentSocket.clientQueue.async {
                        defer { AgentSocket.clientSlots.signal() }
                        AgentSocket.serve(client, box: box)
                    }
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
            Listener.registry.removeIfSame(self, for: path)
            unlinkIfOwned()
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
            unlinkIfOwned()
        }

        private func unlinkIfOwned() {
            guard inode != 0 else { return }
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

    /// The handler crosses to the socket's worker threads and is only ever called on the main actor.
    final class HandlerBox: @unchecked Sendable {
        enum Kind {
            case sync(@MainActor (Data) -> Data)
            case async(@MainActor (Data) async -> Data)
        }
        let kind: Kind
        init(_ handle: @escaping @MainActor (Data) -> Data) { self.kind = .sync(handle) }
        init(async handle: @escaping @MainActor (Data) async -> Data) { self.kind = .async(handle) }
    }

    static func serve(_ client: Int32, box: HandlerBox) {
        defer { close(client) }
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        // Only this user's processes may talk to the app, whatever the socket's mode.
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { return }
        var sendTimeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))

        let request: Data
        switch readReply(client, timeout: 5) {
        case .message(let data):
            request = data
        case .timedOut:
            return
        case .tooLarge:
            let err = JSON.data(AgentError.invalid("request exceeded the \(maxMessageBytes / (1 << 20)) MB limit").json)
            _ = write(client, err + Data("\n".utf8))
            return
        }
        // A probe from another copy checking whether this one listens: nothing to answer.
        guard !request.isEmpty else { return }

        let reply: Data
        switch box.kind {
        case .sync(let handle):
            reply = DispatchQueue.main.sync { MainActor.assumeIsolated { handle(request) } }
        case .async(let handle):
            final class ReplyBox: @unchecked Sendable { var data = Data() }
            let resultBox = ReplyBox()
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                resultBox.data = await handle(request)
                done.signal()
            }
            done.wait()
            reply = resultBox.data
        }
        _ = write(client, reply + Data("\n".utf8))
    }
}
