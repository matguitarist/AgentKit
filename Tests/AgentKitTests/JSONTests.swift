@testable import AgentKit
import Foundation
import Testing

/// Values JSONSerialization can't write used to raise an Objective-C exception and end the app or the command line.
@MainActor
struct JSONTests {
    @Test func aBareStringOrNumberIsWrittenAsItIs() {
        #expect(JSON.string("hello") == #""hello""#)
        #expect(JSON.string(3) == "3")
        #expect(JSON.string(true) == "true")
    }

    @Test func aValueThatIsNotJSONIsRefusedWithoutACrash() throws {
        #expect(!JSON.isValid(["when": Date()]))
        #expect(!JSON.isValid(Double.nan))
        #expect(JSON.isValid(["a": [1, "b", NSNull()]]))
        let error = try #require(throws: AgentError.self) { try JSON.encode(["due": URL(fileURLWithPath: "/tmp")]) }
        #expect(error.code == "invalid")
        #expect(error.message.contains("due"))
    }

    @Test func aCommandReturningADateIsAnErrorNotACrash() throws {
        struct Point { var x = 1 }
        let commands: [AgentCommand<Shelf>] = [
            AgentCommand(name: "when", summary: "A date.", example: "shelf when") { _, _ in ["at": Date()] },
            AgentCommand(name: "where", summary: "A struct.", example: "shelf where") { _, _ in Point() },
            AgentCommand(name: "word", summary: "A bare string.", example: "shelf word") { _, _ in "hello" },
        ]
        let app = AgentApp<Shelf>(name: "Shelf", command: "shelf", commands: commands,
                                  socket: AgentSocket(path: Sample.socketPath(), appName: "Shelf"))
        let shelf = Shelf()
        let router = AgentRouter(app: app, model: { shelf })
        for name in ["when", "where"] {
            let reply = try #require(try JSONSerialization.jsonObject(with: router.handle(JSON.data(["command": name]))) as? JSONObject)
            #expect(reply["ok"] as? Bool == false)
            let error = try #require(reply["error"] as? JSONObject)
            #expect(error["code"] as? String == "invalid")
            #expect((error["message"] as? String)?.contains(name) == true)
        }
        let word = try #require(try JSONSerialization.jsonObject(with: router.handle(JSON.data(["command": "word"]))) as? JSONObject)
        #expect(word["result"] as? String == "hello")
    }

    @Test func theCommandLinePrintsABareResultWithJSON() {
        var printed: [String] = []
        let code = Sample.app().run(["status", "--json"], out: { printed.append($0) }, err: { _ in }) { _, _ in
            Data(#"{"ok":true,"result":"hello"}"#.utf8)
        }
        #expect(code == 0)
        #expect(printed == [#""hello""#])
    }

    @Test func anMCPCallWithABareResultAnswers() throws {
        let answer = Sample.app().answer(JSON.string(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                                      "params": ["name": "status"]])) { _, _ in
            Data(#"{"ok":true,"result":42}"#.utf8)
        }
        let line = try #require(answer)
        let reply = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSONObject)
        let content = try #require((reply["result"] as? JSONObject)?["content"] as? [JSONObject])
        #expect(content.first?["text"] as? String == "42")
    }
}
