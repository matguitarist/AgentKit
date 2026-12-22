@testable import AgentKit
import Foundation
import Testing

@MainActor
final class Access {
    var on = false
}

@MainActor
struct RouterTests {
    let shelf = Shelf()

    func reply(_ router: AgentRouter<Shelf>, _ request: JSONObject) throws -> JSONObject {
        let raw = router.handle(JSON.data(request))
        return try #require(try JSONSerialization.jsonObject(with: raw) as? JSONObject)
    }

    func code(_ reply: JSONObject) -> String? {
        (reply["error"] as? JSONObject)?["code"] as? String
    }

    @Test func runsACommandWithTheModel() throws {
        let router = AgentRouter(app: Sample.app(), model: { shelf })
        let answer = try reply(router, ["command": "items add", "args": ["title": "Milk"]])
        #expect(answer["ok"] as? Bool == true)
        #expect(shelf.items == ["Milk"])
    }

    @Test func refusesWhatIsNotACommand() throws {
        let router = AgentRouter(app: Sample.app(), model: { shelf })
        #expect(code(try reply(router, ["command": "rm -rf"])) == "usage")
        let raw = router.handle(Data("nope".utf8))
        let bad = try #require(try JSONSerialization.jsonObject(with: raw) as? JSONObject)
        #expect(code(bad) == "usage")
    }

    @Test func aStartingAppSaysSo() throws {
        let router = AgentRouter<Shelf>(app: Sample.app(), model: { nil })
        #expect(code(try reply(router, ["command": "status"])) == "app_unavailable")
    }

    @Test func theGateRefusesBeforeAnyCommandRuns() throws {
        let access = Access()
        let router = AgentRouter(app: Sample.app(), model: { shelf }) { command, shelf in
            guard access.on else { throw AgentError.turnedOff("turn it on in Settings") }
            guard !shelf.locked || command.name == "status" else { throw AgentError.locked("Shelf is locked") }
        }
        #expect(code(try reply(router, ["command": "items add", "args": ["title": "Milk"]])) == "turned_off")
        access.on = true
        shelf.locked = true
        #expect(code(try reply(router, ["command": "items add", "args": ["title": "Milk"]])) == "locked")
        #expect(try reply(router, ["command": "status"])["ok"] as? Bool == true)
        #expect(shelf.items.isEmpty)
    }

    @Test func aroundWrapsEachRun() throws {
        let router = AgentRouter(app: Sample.app(), model: { shelf }, around: { shelf, run in
            let actor = shelf.actor
            shelf.actor = "command line"
            defer { shelf.actor = actor }
            return try run()
        })
        _ = try reply(router, ["command": "items add", "args": ["title": "Milk"]])
        #expect(shelf.actors == ["command line"])
        #expect(shelf.actor == "window")
    }

    @Test func numbersAndBooleansInARequestReachTheCommand() throws {
        let router = AgentRouter(app: Sample.app(), model: { shelf })
        let answer = try reply(router, ["command": "items add", "args": ["title": "Milk", "starred": true]])
        #expect(answer["ok"] as? Bool == true, "\(answer)")
        #expect((answer["result"] as? JSONObject)?["starred"] as? Bool == true)
        #expect(shelf.items == ["Milk"])
        let listed = try reply(router, ["command": "items list", "args": ["limit": 0]])
        #expect(((listed["result"] as? JSONObject)?["items"] as? [Any])?.isEmpty == true, "\(listed)")
        // null is left out, like a value not given.
        let nulls = try reply(router, ["command": "items add", "args": ["title": "Eggs", "starred": NSNull()]])
        #expect((nulls["result"] as? JSONObject)?["starred"] as? Bool == false, "\(nulls)")
    }

    @Test func aListOrObjectValueIsRefusedByName() throws {
        let router = AgentRouter(app: Sample.app(), model: { shelf })
        let answer = try reply(router, ["command": "items add", "args": ["title": ["Milk"]]])
        #expect(code(answer) == "usage")
        #expect(((answer["error"] as? JSONObject)?["message"] as? String)?.contains("--title") == true)
        #expect(code(try reply(router, ["command": "items add", "args": "title=Milk"])) == "usage")
        #expect(shelf.items.isEmpty)
    }

    @Test func aMissingPositionalIsNamedWithoutDashes() throws {
        let router = AgentRouter(app: Sample.app(), model: { shelf })
        let answer = try reply(router, ["command": "items show", "args": [String: String]()])
        #expect(code(answer) == "usage")
        let message = (answer["error"] as? JSONObject)?["message"] as? String ?? ""
        #expect(message.contains("missing <id>"), "\(message)")
        #expect(!message.contains("--id"), "\(message)")
        // An option keeps its dashes.
        let added = try reply(router, ["command": "items add", "args": [String: String]()])
        #expect(((added["error"] as? JSONObject)?["message"] as? String)?.contains("missing --title") == true)
    }

    @Test func aCommandsOwnErrorComesBack() throws {
        let router = AgentRouter(app: Sample.app(), model: { shelf })
        #expect(code(try reply(router, ["command": "items show", "args": ["id": "Bread"]])) == "not_found")
    }

    @Test func routerEnforcesValidationAtTheServerBoundary() throws {
        let router = AgentRouter(app: Sample.app(), model: { shelf })
        // Unknown option is refused even on a direct socket call.
        #expect(code(try reply(router, ["command": "items add", "args": ["title": "Milk", "colour": "red"]])) == "usage")
        // `yes` on a non-destructive command is refused.
        #expect(code(try reply(router, ["command": "items add", "args": ["title": "Milk", "yes": true]])) == "usage")
        // Bad integer and bad boolean are refused before running the command.
        #expect(code(try reply(router, ["command": "items list", "args": ["limit": "lots"]])) == "usage")
        #expect(code(try reply(router, ["command": "items add", "args": ["title": "Milk", "starred": "maybe"]])) == "usage")
        #expect(shelf.items.isEmpty)
    }

    @Test func routerDeinitStopsListeningWithoutRetainCycle() {
        let path = Sample.socketPath()
        defer { unlink(path) }
        weak var weakRouter: AgentRouter<Shelf>?
        do {
            let router = AgentRouter(app: Sample.app(path: path), model: { shelf })
            weakRouter = router
            #expect(router.listen())
            #expect(AgentSocket.listenerThreads(path) == 1)
            #expect(FileManager.default.fileExists(atPath: path))
        }
        #expect(weakRouter == nil)
        #expect(AgentSocket.listenerThreads(path) == 0)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func asyncCommandExecutesViaHandleAsyncAndOverSocket() async throws {
        var app = Sample.app()
        app.commands.append(AgentCommand(
            name: "items sync",
            summary: "Async sync.",
            params: [.init(name: "tag", required: true, help: "tag name")],
            example: "shelf items sync --tag fresh"
        ) { args, shelf in
            try await Task.sleep(for: .milliseconds(20))
            let tag = try args.required("tag")
            shelf.items.append("synced:\(tag)")
            return ["synced": tag]
        })
        let router = AgentRouter(app: app, model: { shelf }, aroundAsync: { shelf, run in
            let prev = shelf.actor
            shelf.actor = "async-cli"
            defer { shelf.actor = prev }
            let result = try await run()
            shelf.actors.append(shelf.actor)
            return result
        })
        // Sync handle refuses async command cleanly.
        let syncReply = try reply(router, ["command": "items sync", "args": ["tag": "a"]])
        #expect(code(syncReply) == "invalid")
        // Async handle runs it and applies aroundAsync.
        let raw = await router.handleAsync(JSON.data(["command": "items sync", "args": ["tag": "a"]]))
        let asyncReply = try #require(try JSONSerialization.jsonObject(with: raw) as? JSONObject)
        #expect(asyncReply["ok"] as? Bool == true)
        #expect((asyncReply["result"] as? JSONObject)?["synced"] as? String == "a")
        #expect(shelf.actors == ["async-cli"])

        // End-to-end over the Unix socket without deadlocking MainActor.
        defer { unlink(app.socket.path) }
        #expect(router.listen())
        defer { router.stopListening() }
        let socket = app.socket
        let wireReply = try await Task.detached {
            try socket.send(JSON.data(["command": "items sync", "args": ["tag": "b"]]), launch: false)
        }.value
        let wireObject = try #require(try JSONSerialization.jsonObject(with: wireReply) as? JSONObject)
        #expect(wireObject["ok"] as? Bool == true)
        #expect((wireObject["result"] as? JSONObject)?["synced"] as? String == "b")
        #expect(shelf.items == ["synced:a", "synced:b"])
    }
}

struct MCPTests {
    let app = Sample.app()

    func message(_ object: JSONObject, send: (Data, Bool) throws -> Data = { _, _ in Data() }) throws -> JSONObject {
        let answer = app.answer(JSON.string(object), send: send)
        let line = try #require(answer)
        return try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSONObject)
    }

    @Test func initializeNamesTheServer() throws {
        let reply = try message(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
        let result = try #require(reply["result"] as? JSONObject)
        #expect((result["serverInfo"] as? JSONObject)?["name"] as? String == "shelf")
    }

    @Test func everyCommandIsATool() throws {
        let reply = try message(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let tools = try #require((reply["result"] as? JSONObject)?["tools"] as? [JSONObject])
        #expect(tools.map { $0["name"] as? String } == Sample.commands.map { $0.name.replacingOccurrences(of: " ", with: "_") })
        #expect((tools.last?["annotations"] as? JSONObject)?["destructiveHint"] as? Bool == true)
    }

    @Test func aCallGoesToTheApp() throws {
        var sent: JSONObject?
        let reply = try message(["jsonrpc": "2.0", "id": 3, "method": "tools/call",
                                 "params": ["name": "items_add", "arguments": ["title": "Milk", "starred": true]]]) { request, _ in
            sent = try JSONSerialization.jsonObject(with: request) as? JSONObject
            return JSON.data(["ok": true, "result": ["title": "Milk"]])
        }
        #expect((sent?["args"] as? [String: String]) == ["title": "Milk", "starred": "true"])
        #expect((reply["result"] as? JSONObject)?["isError"] as? Bool == false)
    }

    @Test func aCallIsCheckedLikeTheCommandLineBeforeItIsSent() throws {
        let bad: [(String, JSONObject)] = [
            ("items_add", [:]),                                   // missing title
            ("items_add", ["title": "Milk", "colour": "red"]),    // no such option
            ("items_add", ["title": "Milk", "yes": true]),        // yes on a command that isn't destructive
            ("items_list", ["limit": "lots"]),                    // not a whole number
            ("items_add", ["title": "Milk", "starred": "maybe"]), // not a boolean
        ]
        for (name, arguments) in bad {
            var sent = false
            let reply = try message(["jsonrpc": "2.0", "id": 5, "method": "tools/call",
                                     "params": ["name": name, "arguments": arguments]]) { _, _ in
                sent = true
                return JSON.data(["ok": true, "result": [:] as JSONObject])
            }
            let result = try #require(reply["result"] as? JSONObject)
            #expect(result["isError"] as? Bool == true, "\(name) \(arguments)")
            #expect(!sent, "\(name) \(arguments)")
            let text = (result["content"] as? [JSONObject])?.first?["text"] as? String ?? ""
            #expect(text.contains("\"usage\""), "\(text)")
        }
    }

    @Test func aCommandWithAnUnderscoreIsItsOwnTool() throws {
        var app = Sample.app()
        app.commands += [
            AgentCommand(name: "items mark_done", summary: "One word.", example: "shelf items mark_done") { _, _ in "underscore" },
            AgentCommand(name: "items mark done", summary: "Two words.", example: "shelf items mark done") { _, _ in "space" },
        ]
        let names = app.commands.map(app.toolName(for:))
        #expect(Set(names).count == names.count, "\(names)")
        for command in app.commands {
            #expect(app.command(forTool: app.toolName(for: command))?.name == command.name)
        }
        #expect(app.toolName(for: try #require(app.command(named: "items add"))) == "items_add")
        // The call reaches the command its tool stands for.
        let listed = try #require(app.answer(JSON.string(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])) { _, _ in Data() })
        for name in ["items_mark__done", "items_mark_done"] { #expect(listed.contains("\"\(name)\"")) }
        var sent: [String] = []
        for tool in ["items_mark__done", "items_mark_done"] {
            _ = app.answer(JSON.string(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": tool]])) { request, _ in
                sent.append((try JSONSerialization.jsonObject(with: request) as? JSONObject)?["command"] as? String ?? "")
                return JSON.data(["ok": true, "result": [:] as JSONObject])
            }
        }
        #expect(sent == ["items mark_done", "items mark done"])
    }

    @Test func aListArgumentIsRefusedInsteadOfSentAsText() throws {
        var sent = false
        let reply = try message(["jsonrpc": "2.0", "id": 6, "method": "tools/call",
                                 "params": ["name": "items_add", "arguments": ["title": ["Milk", "Eggs"]]]]) { _, _ in
            sent = true
            return JSON.data(["ok": true, "result": [:] as JSONObject])
        }
        #expect((reply["result"] as? JSONObject)?["isError"] as? Bool == true)
        #expect(!sent)
    }

    @Test func anUnknownToolIsAnError() throws {
        let reply = try message(["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "rm"]])
        #expect((reply["result"] as? JSONObject)?["isError"] as? Bool == true)
    }

    @Test func notificationsGetNoAnswer() {
        #expect(app.answer(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) { _, _ in Data() } == nil)
        #expect(app.answer("   ") { _, _ in Data() } == nil)
    }

    @Test func malformedJSONReturnsParseErrorAndNullIDReturnsInvalidRequest() throws {
        let parseLine = try #require(app.answer("not json") { _, _ in Data() })
        let parseReply = try #require(try JSONSerialization.jsonObject(with: Data(parseLine.utf8)) as? JSONObject)
        #expect((parseReply["error"] as? JSONObject)?["code"] as? Int == -32700)
        #expect(parseReply["id"] is NSNull)

        var called = false
        let nullIDLine = try #require(app.answer(#"{"jsonrpc":"2.0","id":null,"method":"tools/call","params":{"name":"status"}}"#) { _, _ in
            called = true
            return Data()
        })
        let nullIDReply = try #require(try JSONSerialization.jsonObject(with: Data(nullIDLine.utf8)) as? JSONObject)
        #expect((nullIDReply["error"] as? JSONObject)?["code"] as? Int == -32600)
        #expect(!called)

        let arrayLine = try #require(app.answer("[1,2,3]") { _, _ in Data() })
        let arrayReply = try #require(try JSONSerialization.jsonObject(with: Data(arrayLine.utf8)) as? JSONObject)
        #expect((arrayReply["error"] as? JSONObject)?["code"] as? Int == -32600)
    }

    @Test func initializeExposesConfiguredAppVersion() throws {
        var versioned = Sample.app()
        versioned.appVersion = "3.2.0"
        let line = try #require(versioned.answer(JSON.string(["jsonrpc": "2.0", "id": 1, "method": "initialize"])) { _, _ in Data() })
        let reply = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSONObject)
        let info = try #require((reply["result"] as? JSONObject)?["serverInfo"] as? JSONObject)
        #expect(info["version"] as? String == "3.2.0")
    }

    @Test func mcpErrorsHaveUnifiedJSONShapeIncludingAppErrorsAndInvalidReplies() throws {
        // App-returned error
        let appErrReply = try message(["jsonrpc": "2.0", "id": 10, "method": "tools/call",
                                       "params": ["name": "status"]]) { _, _ in
            JSON.data(AgentError.locked("Shelf is locked").json)
        }
        let appErrResult = try #require(appErrReply["result"] as? JSONObject)
        #expect(appErrResult["isError"] as? Bool == true)
        let appErrText = try #require((appErrResult["content"] as? [JSONObject])?.first?["text"] as? String)
        let appErrJSON = try #require(try JSONSerialization.jsonObject(with: Data(appErrText.utf8)) as? JSONObject)
        #expect(appErrJSON["ok"] as? Bool == false)
        #expect((appErrJSON["error"] as? JSONObject)?["code"] as? String == "locked")

        // Empty / invalid app reply produces a clear structured error
        for badReply in [Data(), Data("not-json".utf8), Data(#"{"weird":1}"#.utf8)] {
            let reply = try message(["jsonrpc": "2.0", "id": 11, "method": "tools/call",
                                     "params": ["name": "status"]]) { _, _ in badReply }
            let result = try #require(reply["result"] as? JSONObject)
            #expect(result["isError"] as? Bool == true)
            let text = try #require((result["content"] as? [JSONObject])?.first?["text"] as? String)
            let parsed = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONObject)
            #expect(parsed["ok"] as? Bool == false)
            #expect((parsed["error"] as? JSONObject)?["code"] as? String == "invalid")
        }
    }

    @Test func toolNamesAreSanitizedAndCappedAt64CharsWithO1Lookup() throws {
        var custom = Sample.app()
        let longPrefix = String(repeating: "a", count: 65)
        custom.commands += [
            AgentCommand(name: "api/v1:fetch!café", summary: "Special chars.", example: "shelf api") { _, _ in "ok" },
            AgentCommand(name: longPrefix + "1", summary: "Long 1.", example: "shelf long1") { _, _ in "1" },
            AgentCommand(name: longPrefix + "2", summary: "Long 2.", example: "shelf long2") { _, _ in "2" },
        ]
        let validRegex = /^[a-zA-Z0-9_-]{1,64}$/
        var seen = Set<String>()
        for cmd in custom.commands {
            let name = custom.toolName(for: cmd)
            #expect(name.wholeMatch(of: validRegex) != nil, "invalid tool name: \(name)")
            #expect(seen.insert(name).inserted, "duplicate tool name: \(name)")
            #expect(custom.command(forTool: name)?.name == cmd.name)
        }
    }
}
