@testable import AgentKit
import Foundation
import Testing

struct ParseTests {
    let app = Sample.app()

    func command(_ name: String) throws -> AgentCommand<Shelf> {
        try #require(app.command(named: name))
    }

    @Test func optionsBooleansAndPositionals() throws {
        #expect(try app.parse(["--title", "Milk", "--starred"], for: command("items add")) == ["title": "Milk", "starred": "true"])
        #expect(try app.parse(["--starred", "false", "--title", "Milk"], for: command("items add")) == ["title": "Milk", "starred": "false"])
        #expect(try app.parse(["Milk"], for: command("items show")) == ["id": "Milk"])
    }

    @Test func aMissingRequiredValueSaysWhatAndShowsTheExample() throws {
        let error = try #require(throws: AgentError.self) { try app.parse([], for: command("items add")) }
        #expect(error.code == "usage" && error.exit == 2)
        #expect(error.message.contains("--title") && error.message.contains("shelf items add --title Milk"))
    }

    @Test func anUnknownOptionNamesTheHelp() throws {
        let error = try #require(throws: AgentError.self) { try app.parse(["--colour", "red"], for: command("items add")) }
        #expect(error.message.contains("shelf items add --help"))
    }

    @Test func yesOnlyForDestructiveCommands() throws {
        #expect(try app.parse(["Milk", "--yes"], for: command("items delete")) == ["id": "Milk", "yes": "true"])
        #expect(throws: AgentError.self) { try app.parse(["--title", "Milk", "--yes"], for: command("items add")) }
    }

    @Test func zeroAndOneAfterABooleanAreItsValue() throws {
        #expect(try app.parse(["--title", "Milk", "--starred", "0"], for: command("items add")) == ["title": "Milk", "starred": "0"])
        #expect(try app.parse(["--starred", "1", "--title", "Milk"], for: command("items add")) == ["title": "Milk", "starred": "1"])
        #expect(try app.parse(["--starred", "No", "--title", "Milk"], for: command("items add")) == ["title": "Milk", "starred": "No"])
    }

    @Test func aValueOptionAtTheEndNeedsItsValue() throws {
        #expect(throws: AgentError.self) { try app.parse(["--title"], for: command("items add")) }
    }

    @Test func theCommandLineChecksNumbersAndBooleans() throws {
        #expect(throws: AgentError.self) { try app.parse(["--limit", "lots"], for: command("items list")) }
        #expect(try app.parse(["--limit", "3"], for: command("items list")) == ["limit": "3"])
        #expect(throws: AgentError.self) { try app.validate(["title": "Milk", "starred": "maybe"], for: command("items add")) }
    }

    @Test func argsReadNumbersAndBooleans() throws {
        let args = AgentArgs(values: ["limit": "3", "flag": "no", "bad": "x"])
        #expect(try args.int("limit", default: 50) == 3)
        #expect(try args.int("missing", default: 50) == 50)
        #expect(try args.bool("flag") == false)
        #expect(throws: AgentError.self) { try args.int("bad", default: 0) }
        #expect(throws: AgentError.self) { try args.bool("bad") }
        #expect(!args.confirmed)
    }

    @Test func argsNameAPositionalWithoutDashes() throws {
        let args = AgentArgs(values: ["count": "x"], positional: ["id", "count"])
        #expect(try #require(throws: AgentError.self) { try args.required("id") }.message == "missing <id>")
        #expect(try #require(throws: AgentError.self) { try args.int("count", default: 0) }.message.hasPrefix("<count> must be"))
        #expect(try #require(throws: AgentError.self) { try AgentArgs(values: [:]).required("title") }.message == "missing --title")
    }

    @Test func equalsOptionValuesAndEndOfOptionsWork() throws {
        #expect(try app.parse(["--title=Milk", "--starred=false"], for: command("items add")) == ["title": "Milk", "starred": "false"])
        #expect(try app.parse(["--title=a=b=c"], for: command("items add")) == ["title": "a=b=c"])
        #expect(try app.parse(["--limit=12"], for: command("items list")) == ["limit": "12"])
        #expect(try app.parse(["--", "--json"], for: command("items show")) == ["id": "--json"])
        #expect(try app.parse(["--", "-h"], for: command("items show")) == ["id": "-h"])
        #expect(try app.parse(["--", "--unknown"], for: command("items show")) == ["id": "--unknown"])
    }

    @Test func yesAcceptsExplicitFalseAndZero() throws {
        #expect(try app.parse(["Milk", "--yes", "false"], for: command("items delete")) == ["id": "Milk", "yes": "false"])
        #expect(try app.parse(["Milk", "--yes", "0"], for: command("items delete")) == ["id": "Milk", "yes": "0"])
        #expect(try app.parse(["Milk", "--yes=false"], for: command("items delete")) == ["id": "Milk", "yes": "false"])
        #expect(try app.parse(["--yes", "false", "Milk"], for: command("items delete")) == ["id": "Milk", "yes": "false"])
        #expect(throws: AgentError.self) { try app.parse(["Milk", "--yes=maybe"], for: command("items delete")) }
    }

    @Test func booleanFlagsDoNotStealRequiredPositionals() throws {
        for literal in ["0", "1", "yes", "no"] {
            #expect(try app.parse(["--yes", literal], for: command("items delete")) == ["yes": "true", "id": literal])
        }
        // With an explicit inline boolean value, the positional still receives the literal.
        #expect(try app.parse(["--yes=false", "0"], for: command("items delete")) == ["yes": "false", "id": "0"])
    }

    @Test func emptyStringOptionValuesAreHandledCleanly() throws {
        #expect(try app.parse(["--title", "Milk", "--starred", ""], for: command("items add")) == ["title": "Milk", "starred": ""])
        #expect(try app.parse(["--title", ""], for: command("items add")) == ["title": ""])
        #expect(try app.parse(["--title="], for: command("items add")) == ["title": ""])
    }
}

struct HelpTests {
    let app = Sample.app()

    @Test func helpListsEveryCommandAndTheExitCodes() {
        let help = app.help([], json: false)
        #expect(help.hasPrefix("shelf: drive Shelf from the shell."))
        for command in Sample.commands { #expect(help.contains(command.name)) }
        #expect(help.contains("6 locked"))
    }

    @Test func usageShowsTheSynopsis() throws {
        let usage = app.usage(try #require(app.command(named: "items delete")))
        #expect(usage.contains("shelf items delete <id> [--yes]"))
        #expect(usage.contains("Example: shelf items delete Milk --yes"))
    }

    @Test func usageDoesNotTruncateLongOptionNames() {
        let longCommand = AgentCommand<Shelf>(
            name: "items archive",
            summary: "Archive items.",
            params: [.init(name: "include-archived-items", kind: .boolean, help: "include already archived items")],
            example: "shelf items archive --include-archived-items",
            destructive: true
        ) { _, _ in [:] as JSONObject }
        let usage = app.usage(longCommand)
        #expect(usage.contains("--include-archived-items  include already archived items"))
        #expect(usage.contains("--yes"))
    }

    @Test func schemaMarksRequiredAndYes() throws {
        let schema = app.schema(try #require(app.command(named: "items delete")))
        let input = try #require(schema["inputSchema"] as? JSONObject)
        #expect(input["required"] as? [String] == ["id"])
        #expect((input["properties"] as? JSONObject)?["yes"] != nil)
        #expect(schema["destructive"] as? Bool == true)
    }

    @Test func plainOutputPutsLeadingKeysFirst() {
        #expect(app.plain(["items": [["title": "Milk", "id": "1", "done": true]]]) == "id: 1  title: Milk  done: yes")
        #expect(app.plain(["items": [JSONObject]()]) == "(none)")
        #expect(app.plain(["markdown": "# Notes"]) == "# Notes")
        #expect(app.plain(["title": "Box", "count": 2]) == "title: Box  count: 2")
    }

    @Test func namedListsLeaveOtherListsInTheRecord() {
        var app = Sample.app()
        app.listKeys = ["items"]
        #expect(app.plain(["title": "Box", "parts": [["name": "screw"]]]) == "title: Box\nparts:\n  name: screw")
        #expect(app.plain(["items": [["title": "Milk"]], "total": 1]) == "title: Milk")
    }
}

@MainActor
struct CLITests {
    @Test func aCommandGoesThroughTheTransportAndPrintsItsResult() throws {
        let app = Sample.app()
        var sent: JSONObject?
        var printed: [String] = []
        let code = app.run(["items", "add", "--title", "Milk", "--json"], out: { printed.append($0) }, err: { _ in }) { request, launch in
            sent = try JSONSerialization.jsonObject(with: request) as? JSONObject
            #expect(launch)
            return JSON.data(["ok": true, "result": ["title": "Milk"]])
        }
        #expect(code == 0)
        #expect(sent?["command"] as? String == "items add")
        #expect(printed == [#"{"title":"Milk"}"#])
    }

    @Test func anErrorFromTheAppKeepsItsExitCode() {
        let app = Sample.app()
        var printed: [String] = []
        let code = app.run(["status", "--json"], out: { printed.append($0) }, err: { _ in }) { _, _ in
            JSON.data(AgentError.locked("Shelf is locked").json)
        }
        #expect(code == 6)
        #expect(printed.first?.contains("\"locked\"") == true)
    }

    @Test func appFlagsOpenTheAppInstead() {
        #expect(Sample.app().run(["-NSDocumentRevisionsDebugMode", "YES"], out: { _ in }, err: { _ in }) { _, _ in Data() } == nil)
        #expect(Sample.app().run([], out: { _ in }, err: { _ in }) { _, _ in Data() } == nil)
    }

    @Test func ourFlagsFirstStillRunTheCommand() {
        var sent: [(JSONObject?, Bool)] = []
        var printed: [String] = []
        for arguments in [["--json", "status"], ["--no-launch", "status", "--json"], ["--json", "--no-launch", "status"]] {
            let code = Sample.app().run(arguments, out: { printed.append($0) }, err: { _ in }) { request, launch in
                sent.append((try JSONSerialization.jsonObject(with: request) as? JSONObject, launch))
                return JSON.data(["ok": true, "result": ["items": 0]])
            }
            #expect(code == 0)
        }
        #expect(sent.map { $0.0?["command"] as? String } == ["status", "status", "status"])
        #expect(sent.map(\.1) == [true, false, false])
        #expect(printed == [#"{"items":0}"#, #"{"items":0}"#, #"{"items":0}"#])
        // Help and version too.
        #expect(Sample.app().run(["--json", "help"], out: { _ in }, err: { _ in }) { _, _ in Data() } == 0)
    }

    @Test func noLaunchIsPassedOn() {
        var launched: Bool?
        _ = Sample.app().run(["status", "--no-launch"], out: { _ in }, err: { _ in }) { _, launch in
            launched = launch
            return JSON.data(["ok": true, "result": [:] as JSONObject])
        }
        #expect(launched == false)
    }

    @Test func aVerbRunsWithoutTheApp() {
        var app = Sample.app()
        app.verbs = [.init(name: "hook", summary: "Runs alone.") { args in Int32(args.count) }]
        #expect(app.run(["hook", "a", "b"], out: { _ in }, err: { _ in }) { _, _ in Issue.record("sent"); return Data() } == 2)
        #expect(app.help([], json: false).contains("hook"))
    }

    @Test func eachCommandWaitsAsLongAsItSays() {
        var app = Sample.app()
        app.commands.append(AgentCommand(name: "items export", summary: "Slow.", example: "shelf items export",
                                         timeout: 600) { _, _ in [:] as JSONObject })
        var waits: [TimeInterval] = []
        let send: (Data, Bool, TimeInterval) throws -> Data = { _, _, timeout in
            waits.append(timeout)
            return JSON.data(["ok": true, "result": [:] as JSONObject])
        }
        _ = app.run(["items", "export"], out: { _ in }, err: { _ in }, send: send)
        _ = app.run(["status"], out: { _ in }, err: { _ in }, send: send)
        app.timeout = 90
        _ = app.run(["status"], out: { _ in }, err: { _ in }, send: send)
        _ = app.answer(JSON.string(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "items_export"]]), send: send)
        #expect(waits == [600, 30, 90, 600])
    }

    @Test func prepareChangesTheValuesBeforeTheyAreSent() throws {
        var app = Sample.app()
        app.prepare = { _, values, stdin in values.merging(["title": stdin ? "from stdin" : "by path"]) { _, new in new } }
        var sent: JSONObject?
        _ = app.run(["items", "add", "--title", "x"], out: { _ in }, err: { _ in }) { request, _ in
            sent = try JSONSerialization.jsonObject(with: request) as? JSONObject
            return JSON.data(["ok": true, "result": [:] as JSONObject])
        }
        #expect((sent?["args"] as? [String: String])?["title"] == "from stdin")
    }

    @Test func globalFlagsAsOptionValuesAreNotStrippedOrIntercepted() throws {
        let app = Sample.app()
        for value in ["--json", "-h", "--help", "--no-launch"] {
            var sent: JSONObject?
            var launched: Bool?
            var printed: [String] = []
            let code = app.run(["items", "add", "--title", value], out: { printed.append($0) }, err: { _ in }) { request, launch in
                sent = try JSONSerialization.jsonObject(with: request) as? JSONObject
                launched = launch
                return JSON.data(["ok": true, "result": ["title": value]])
            }
            #expect(code == 0, "failed for value \(value)")
            #expect((sent?["args"] as? [String: String])?["title"] == value)
            #expect(launched == true)
            #expect(printed == ["title: \(value)"])
        }
        // After `--`, global flags are treated as positional values too.
        var sentPositional: JSONObject?
        let code = app.run(["items", "show", "--", "--json"], out: { _ in }, err: { _ in }) { request, _ in
            sentPositional = try JSONSerialization.jsonObject(with: request) as? JSONObject
            return JSON.data(["ok": true, "result": ["title": "--json"]])
        }
        #expect(code == 0)
        #expect((sentPositional?["args"] as? [String: String])?["id"] == "--json")
    }

    @Test func completionsGenerateScriptsForZshBashAndFish() throws {
        let app = Sample.app()
        for (shell, marker) in [("zsh", "#compdef shelf"), ("bash", "complete -F _shelf_completions shelf"), ("fish", "complete -c shelf")] {
            var printed: [String] = []
            let code = app.run(["completions", shell], out: { printed.append($0) }, err: { _ in }) { _, _ in
                Issue.record("completions should not contact the app")
                return Data()
            }
            #expect(code == 0)
            let script = try #require(printed.first)
            #expect(script.contains(marker))
            #expect(script.contains("items"))
            #expect(script.contains("title"))
        }
        var errors: [String] = []
        let badCode = app.run(["completions", "powershell"], out: { _ in }, err: { errors.append($0) }) { _, _ in Data() }
        #expect(badCode == 2)
        #expect(errors.first?.contains("unsupported shell") == true)
    }

    @Test func versionReportsConfiguredAppVersion() {
        var app = Sample.app()
        app.appVersion = "2.4.1"
        var plain: [String] = []
        #expect(app.run(["--version"], out: { plain.append($0) }, err: { _ in }) { _, _ in Data() } == 0)
        #expect(plain == ["shelf 2.4.1"])
        var jsonOut: [String] = []
        #expect(app.run(["version", "--json"], out: { jsonOut.append($0) }, err: { _ in }) { _, _ in Data() } == 0)
        #expect(jsonOut == [#"{"version":"2.4.1"}"#])
    }
}
