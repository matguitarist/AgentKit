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
