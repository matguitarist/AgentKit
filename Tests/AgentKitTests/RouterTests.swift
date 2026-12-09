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
        #expect(app.answer("not json") { _, _ in Data() } == nil)
    }
}
