@testable import AgentKit
import Foundation
import Testing

@MainActor
struct SocketTests {
    @Test func onlyTheOwnerCanOpenTheSocket() async throws {
        let path = Sample.socketPath()
        defer { unlink(path) }
        let shelf = Shelf()
        let router = AgentRouter(app: Sample.app(path: path), model: { shelf })
        #expect(router.listen())
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        #expect((attributes[.ownerAccountID] as? Int) == Int(getuid()))
    }

    @Test func aRequestGoesThroughTheSocketAndBack() async throws {
        let path = Sample.socketPath()
        defer { unlink(path) }
        let shelf = Shelf()
        let app = Sample.app(path: path)
        #expect(AgentRouter(app: app, model: { shelf }).listen())
        let socket = app.socket
        // The command line blocks its thread, so it runs off the main actor, which answers.
        let reply = try await Task.detached {
            try socket.send(JSON.data(["command": "items add", "args": ["title": "Milk"]]), launch: false)
        }.value
        let object = try #require(try JSONSerialization.jsonObject(with: reply) as? JSONObject)
        #expect(object["ok"] as? Bool == true)
        #expect(shelf.items == ["Milk"])
    }

    @Test func aSecondCopyDoesNotTakeTheSocketFromTheFirst() async throws {
        let path = Sample.socketPath()
        defer { unlink(path) }
        let socket = AgentSocket(path: path, appName: "Shelf")
        #expect(socket.listen { _ in Data(#"{"ok":true,"result":"first"}"#.utf8) })
        // Another copy of the app: same path, its own listener.
        let other = AgentSocket(path: path, appName: "Shelf")
        let second = await Task.detached { other.listen { _ in Data(#"{"ok":true,"result":"second"}"#.utf8) } }.value
        #expect(!second)
        let reply = try await Task.detached { try socket.send(Data("{}".utf8), launch: false) }.value
        #expect(String(decoding: reply, as: UTF8.self).contains("first"))
    }

    @Test func stopListeningEndsTheThreadAndRemovesTheSocket() async throws {
        let path = Sample.socketPath()
        defer { unlink(path) }
        let socket = AgentSocket(path: path, appName: "Shelf")
        #expect(socket.listen { _ in Data(#"{"ok":true}"#.utf8) })
        // A second listen in the same app starts nothing.
        #expect(!socket.listen { _ in Data() })
        #expect(AgentSocket.listenerThreads(path) == 1)
        #expect(socket.stopListening())
        #expect(AgentSocket.listenerThreads(path) == 0)
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(throws: AgentError.self) { try socket.send(Data("{}".utf8), launch: false) }
        // And it can listen again.
        #expect(socket.listen { _ in Data(#"{"ok":true}"#.utf8) })
        #expect(socket.stopListening())
        #expect(!socket.stopListening())
    }

    @Test func listeningLeavesTheProcessUmaskAlone() async throws {
        // Another thread of the app saves files while the socket starts: they must keep the app's usual mode.
        let folder = FileManager.default.temporaryDirectory.appending(path: "ak-umask-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let expected = Int(0o666 & ~Self.currentUmask())
        let done = Counter()
        let saver = Task.detached {
            var modes = Set<Int>()
            var index = 0
            while done.value == 0 {
                let path = folder.appending(path: "\(index)").path
                let fd = open(path, O_CREAT | O_WRONLY, 0o666)
                if fd >= 0 {
                    var status = stat()
                    fstat(fd, &status)
                    modes.insert(Int(status.st_mode) & 0o777)
                    close(fd)
                }
                unlink(path)
                index += 1
            }
            return modes
        }
        let path = Sample.socketPath()
        defer { unlink(path) }
        let socket = AgentSocket(path: path, appName: "Shelf")
        await Task.detached {
            for _ in 0..<400 {
                _ = socket.listen { _ in Data() }
                _ = socket.stopListening()
            }
        }.value
        done.add()
        let modes = await saver.value
        #expect(modes == [expected], "files made while the socket started: \(modes.map { String($0, radix: 8) })")
        // And the socket itself is still owner-only.
        #expect(socket.listen { _ in Data() })
        #expect((try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) == 0o600)
        #expect(socket.stopListening())
    }

    /// Reads the umask by setting it back at once (no other way exists).
    nonisolated static func currentUmask() -> mode_t {
        let mask = umask(0o022)
        umask(mask)
        return mask
    }

    @Test func aSlowAnswerEndsWithATimeoutError() async throws {
        let path = Sample.socketPath()
        defer { unlink(path) }
        let socket = AgentSocket(path: path, appName: "Shelf")
        #expect(socket.listen { _ in Thread.sleep(forTimeInterval: 1); return Data(#"{"ok":true}"#.utf8) })
        defer { socket.stopListening() }
        let started = Date()
        let error = await Task.detached { () -> AgentError? in
            do { _ = try socket.send(Data("{}".utf8), launch: false, timeout: 0.3); return nil } catch { return error as? AgentError }
        }.value
        #expect(error?.code == "timeout", "\(String(describing: error))")
        #expect(error?.message.contains("Shelf did not answer within 0.3 seconds") == true, "\(String(describing: error))")
        #expect(Date().timeIntervalSince(started) < 1.5)
        // Waiting long enough gets the answer.
        let reply = try await Task.detached { try socket.send(Data("{}".utf8), launch: false, timeout: 5) }.value
        #expect(String(decoding: reply, as: UTF8.self).contains("ok"))
    }

    @Test func aRouterStopsListening() {
        let path = Sample.socketPath()
        defer { unlink(path) }
        let shelf = Shelf()
        let router = AgentRouter(app: Sample.app(path: path), model: { shelf })
        #expect(router.listen())
        #expect(router.stopListening())
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func aFailingAcceptBacksOffInsteadOfSpinning() async throws {
        let path = Sample.socketPath()
        defer { unlink(path) }
        let socket = AgentSocket(path: path, appName: "Shelf")
        let calls = Counter()
        // Out of file descriptors on every accept, with a client waiting so the socket stays readable.
        let started = socket.listen(handle: { _ in Data() }, accept: { _ in calls.add(); return (-1, EMFILE) })
        #expect(started)
        let client = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(client) }
        var address = try AgentSocket.address(path)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(connected == 0)
        try await Task.sleep(for: .seconds(1))
        #expect(calls.value > 0 && calls.value < 20)
        #expect(socket.stopListening())
        #expect(AgentSocket.listenerThreads(path) == 0)
    }

    @Test func aStaleSocketFileIsReplaced() async throws {
        let path = Sample.socketPath()
        defer { unlink(path) }
        // Left by a copy that quit without cleaning up: a file nobody listens on.
        #expect(FileManager.default.createFile(atPath: path, contents: nil))
        let socket = AgentSocket(path: path, appName: "Shelf")
        #expect(socket.listen { _ in Data(#"{"ok":true}"#.utf8) })
        let reply = try await Task.detached { try socket.send(Data("{}".utf8), launch: false) }.value
        #expect(String(decoding: reply, as: UTF8.self).contains("ok"))
    }

    @Test func nothingListeningAndNoLaunchSaysTheAppIsNotRunning() throws {
        let socket = AgentSocket(path: Sample.socketPath(), appName: "Shelf")
        let error = try #require(throws: AgentError.self) { try socket.send(Data("{}".utf8), launch: false) }
        #expect(error.code == "app_unavailable" && error.exit == 4)
        #expect(error.message.contains("Shelf is not running"))
    }

    @Test func aPathTooLongIsRefused() {
        let long = "/tmp/" + String(repeating: "x", count: 120) + ".sock"
        #expect(throws: AgentError.self) { try AgentSocket.address(long) }
        #expect(!AgentSocket(path: long, appName: "Shelf").listen { $0 })
    }

    @Test func sendingOnAPathTooLongSaysSoInsteadOfOpeningTheApp() throws {
        let long = "/tmp/" + String(repeating: "x", count: 120) + ".sock"
        let socket = AgentSocket(path: long, appName: "Shelf")
        let error = try #require(throws: AgentError.self) { try socket.send(Data("{}".utf8), launch: false) }
        #expect(error.code == "invalid")
        #expect(error.message.contains("too long"))
    }

    @Test func theStandardPathHonorsTestSwitchesOnlyWhenAllowed() {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ak-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let env = ["APP_STORE": "/tmp/x.store", "APP_AGENT_SOCKET": "/tmp/y.sock"]
        #expect(AgentSocket.standardPath(folder: folder, env: env) == "/tmp/y.sock")
        #expect(AgentSocket.standardPath(folder: folder, env: ["APP_STORE": "/tmp/x.store"]) == "/tmp/x.store.sock")
        #expect(AgentSocket.standardPath(folder: folder, allowsOverrides: false, env: env) == folder.appending(path: "agent.sock").path)
    }

    @Test func onlyATestRunOpensASecondCopy() {
        let socket = AgentSocket(path: "/tmp/s.sock", appName: "Shelf")
        #expect(socket.openArguments(bundle: "/A.app", env: [:]) == ["-g", "/A.app"])
        let test = socket.openArguments(bundle: "/A.app", env: ["APP_STORE": "/tmp/x.store"])
        #expect(test.prefix(3) == ["-g", "-n", "/A.app"])
        #expect(test.contains("APP_STORE=/tmp/x.store"))
        #expect(test.suffix(5) == ["--args", "-ApplePersistenceIgnoreState", "YES", "-AppleLanguages", "(en)"])
        let release = AgentSocket(path: "/tmp/s.sock", appName: "Shelf", allowsTestCopies: false)
        #expect(release.openArguments(bundle: "/A.app", env: ["APP_STORE": "/tmp/x.store"]) == ["-g", "/A.app"])
    }
}
