import Foundation

/// The app binary is also its command line. With a command after it, it runs that command against the running app
/// and exits; without one, it opens the app.
///   <command> help                         every command, with examples
///   <command> tasks add --title "Milk"     run one command
///   <command> tasks list --json            one JSON object on stdout
///   <command> completions zsh              shell completions (zsh, bash, fish)
///   <command> mcp                          an MCP server on stdin and stdout
/// Exit codes: 0 ok, 1 error, 2 usage, 3 not found, 4 app not running, 5 access off, 6 locked.
extension AgentApp {
    /// Runs the command line when there is a command after the app's name, and returns its exit code; nil when the
    /// app should open normally.
    ///
    ///     @main enum Main {
    ///         static func main() {
    ///             if let code = agent.runIfRequested() { exit(code) }
    ///             MyApp.main()
    ///         }
    ///     }
    public func runIfRequested(arguments: [String] = Array(CommandLine.arguments.dropFirst())) -> Int32? {
        run(arguments, out: { print($0) }, err: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
            send: { try socket.send($0, launch: $1, timeout: $2) })
    }

    /// The command line with a way to the app that ignores the timeout, for tests.
    func run(_ arguments: [String], out: (String) -> Void, err: (String) -> Void,
             send: (Data, Bool) throws -> Data) -> Int32? {
        run(arguments, out: out, err: err, send: { request, launch, _ in try send(request, launch) })
    }

    /// The command line with its output and the way to the app given, for tests.
    func run(_ arguments: [String], out: (String) -> Void, err: (String) -> Void, send: Send) -> Int32? {
        guard !arguments.isEmpty else { return nil }
        // Parse leading global flags only in flag positions before the command: `--json tasks list`.
        var json = false
        var launch = true
        var leading = 0
        while leading < arguments.count {
            if arguments[leading] == "--json" {
                json = true
                leading += 1
            } else if arguments[leading] == "--no-launch" {
                launch = false
                leading += 1
            } else {
                break
            }
        }
        let words = leading < arguments.count ? Array(arguments[leading...]) : ["help"]
        // macOS and Xcode pass flags like -NSDocumentRevisionsDebugMode. Not ours unless a global flag came first.
        guard let first = words.first,
              leading > 0 || !first.hasPrefix("-") || ["--help", "-h", "--version"].contains(first) else {
            return nil
        }
        do {
            switch first {
            case "help", "--help", "-h":
                var rest = Array(words.dropFirst())
                if rest.contains("--json") {
                    json = true
                    rest.removeAll { $0 == "--json" }
                }
                out(help(rest, json: json))
                return 0
            case "--version", "version":
                if words.dropFirst().contains("--json") { json = true }
                out(json ? JSON.string(["version": resolvedVersion]) : "\(command) \(resolvedVersion)")
                return 0
            case "completions":
                let rest = Array(words.dropFirst())
                guard rest.count == 1 else {
                    throw AgentError.usage("usage: \(command) completions <zsh|bash|fish>")
                }
                out(try completions(for: rest[0]))
                return 0
            case "mcp":
                serveMCP()
                return 0
            default:
                if let verb = verbs.first(where: { $0.name == first }) { return verb.run(Array(words.dropFirst())) }
                let outcome = try performCLI(words, json: json, launch: launch, send: send)
                json = outcome.json
                out(json ? JSON.string(outcome.result) : plain(outcome.result))
                return 0
            }
        } catch let error as AgentError {
            let outputJSON = json || hasTrailingJSONFlag(in: words)
            outputJSON ? out(JSON.string(error.json)) : err("\(command): \(error.message)")
            return error.exit
        } catch {
            let outputJSON = json || hasTrailingJSONFlag(in: words)
            let error = AgentError.invalid(error.localizedDescription)
            outputJSON ? out(JSON.string(error.json)) : err("\(command): \(error.message)")
            return 1
        }
    }

    /// Fallback check for `--json` in flag position when command matching or parsing threw before returning `json`.
    private func hasTrailingJSONFlag(in words: [String]) -> Bool {
        guard let command = matchCommand(in: words) else {
            return words.contains("--json")
        }
        let rest = Array(words.dropFirst(command.words.count))
        var afterDoubleDash = false
        var index = 0
        while index < rest.count {
            let word = rest[index]
            if afterDoubleDash { break }
            if word == "--" { afterDoubleDash = true; index += 1; continue }
            if word == "--json", !command.params.contains(where: { $0.name == "json" }) { return true }
            if word.hasPrefix("--"), !word.contains("=") {
                let name = String(word.dropFirst(2))
                if let param = command.params.first(where: { $0.name == name }), param.kind != .boolean {
                    index += 2
                    continue
                }
            }
            index += 1
        }
        return false
    }

    private func matchCommand(in words: [String]) -> AgentCommand<Model>? {
        commands
            .filter { words.starts(with: $0.words) }
            .max(by: { $0.words.count < $1.words.count })
    }

    /// Sends one command to the app and returns its result, or throws its error.
    func perform(_ words: [String], launch: Bool = true, send: Send) throws -> Any {
        try performCLI(words, json: false, launch: launch, send: send).result
    }

    private func performCLI(_ words: [String], json: Bool, launch: Bool, send: Send) throws -> (result: Any, json: Bool) {
        guard let command = matchCommand(in: words) else {
            throw AgentError.usage("unknown command \"\(words.prefix(2).joined(separator: " "))\". Run `\(self.command) help`")
        }
        let rest = Array(words.dropFirst(command.words.count))
        let parsed = try parseCLI(rest, for: command)
        let effectiveJSON = json || parsed.json
        if parsed.help {
            return (["markdown": usage(command)], effectiveJSON)
        }
        let effectiveLaunch = launch && !parsed.noLaunch
        var values = parsed.values
        if let prepare { values = try prepare(command.name, values, true) }
        let reply = try send(JSON.data(["command": command.name, "args": values]), effectiveLaunch, timeout(for: command))
        return (try result(of: reply), effectiveJSON)
    }

    /// The result in an answer from the app, or its error thrown.
    func result(of reply: Data) throws -> Any {
        try decodeReply(reply)
    }

    private struct ParsedCLI {
        var values: [String: String] = [:]
        var json = false
        var noLaunch = false
        var help = false
    }

    /// --name value, --name=value, --flag, --, and positional values, checked against the command's params.
    public func parse(_ words: [String], for command: AgentCommand<Model>) throws -> [String: String] {
        try parseInternal(words, for: command, acceptGlobalFlags: false).values
    }

    private func parseCLI(_ words: [String], for command: AgentCommand<Model>) throws -> ParsedCLI {
        try parseInternal(words, for: command, acceptGlobalFlags: true)
    }

    private func parseInternal(_ words: [String], for command: AgentCommand<Model>,
                               acceptGlobalFlags: Bool) throws -> ParsedCLI {
        var parsed = ParsedCLI()
        var positional = command.params.filter(\.positional)
        var afterDoubleDash = false
        var index = 0

        func hasParam(_ name: String) -> Bool {
            command.params.contains { $0.name == name }
        }

        while index < words.count {
            let word = words[index]
            if afterDoubleDash {
                guard !positional.isEmpty else {
                    throw AgentError.usage("unexpected \"\(word)\". Run `\(self.command) \(command.name) --help`")
                }
                parsed.values[positional.removeFirst().name] = word
                index += 1
                continue
            }
            if word == "--" {
                afterDoubleDash = true
                index += 1
                continue
            }
            if acceptGlobalFlags {
                if word == "--json", !hasParam("json") {
                    parsed.json = true
                    index += 1
                    continue
                }
                if word == "--no-launch", !hasParam("no-launch") {
                    parsed.noLaunch = true
                    index += 1
                    continue
                }
                if (word == "--help" || word == "-h"), !hasParam("help") {
                    parsed.help = true
                    index += 1
                    continue
                }
            }
            if word.hasPrefix("--") {
                let raw = String(word.dropFirst(2))
                let name: String
                let inlineValue: String?
                if let eq = raw.firstIndex(of: "=") {
                    name = String(raw[..<eq])
                    inlineValue = String(raw[raw.index(after: eq)...])
                } else {
                    name = raw
                    inlineValue = nil
                }

                if name == "yes", command.destructive {
                    if let inlineValue {
                        parsed.values["yes"] = inlineValue
                        index += 1
                    } else if let next = (index + 1 < words.count ? words[index + 1] : nil),
                              shouldConsumeBooleanValue(next, at: index, words: words, remainingPositionals: positional,
                                                        for: command, acceptGlobalFlags: acceptGlobalFlags) {
                        parsed.values["yes"] = next
                        index += 2
                    } else {
                        parsed.values["yes"] = "true"
                        index += 1
                    }
                    continue
                }
                guard let param = command.params.first(where: { $0.name == name }) else {
                    throw AgentError.usage("\(command.name) has no option --\(name). Run `\(self.command) \(command.name) --help`")
                }
                if let inlineValue {
                    parsed.values[name] = inlineValue
                    index += 1
                } else if param.kind == .boolean {
                    if let next = (index + 1 < words.count ? words[index + 1] : nil),
                       shouldConsumeBooleanValue(next, at: index, words: words, remainingPositionals: positional,
                                                 for: command, acceptGlobalFlags: acceptGlobalFlags) {
                        parsed.values[name] = next
                        index += 2
                    } else {
                        parsed.values[name] = "true"
                        index += 1
                    }
                } else {
                    guard index + 1 < words.count else { throw AgentError.usage("--\(name) needs a value") }
                    parsed.values[name] = words[index + 1]
                    index += 2
                }
            } else {
                guard !positional.isEmpty else {
                    throw AgentError.usage("unexpected \"\(word)\". Run `\(self.command) \(command.name) --help`")
                }
                parsed.values[positional.removeFirst().name] = word
                index += 1
            }
        }
        if parsed.help { return parsed }
        parsed.values = try validate(parsed.values, for: command)
        return parsed
    }

    /// Decides whether a boolean flag should consume `next` as its explicit value instead of leaving it as a
    /// positional argument (e.g. `items delete --yes 0` keeps `"0"` for required `<id>`).
    private func shouldConsumeBooleanValue(_ next: String, at flagIndex: Int, words: [String],
                                           remainingPositionals: [AgentCommand<Model>.Param],
                                           for command: AgentCommand<Model>, acceptGlobalFlags: Bool) -> Bool {
        guard Self.isBoolean(next) else { return false }
        if remainingPositionals.isEmpty { return true }
        let requiredRemaining = remainingPositionals.filter(\.required).count
        let positionalsAfterNext = countRemainingPositionals(in: words, from: flagIndex + 2,
                                                             for: command, acceptGlobalFlags: acceptGlobalFlags)
        return positionalsAfterNext >= requiredRemaining
    }

    private func countRemainingPositionals(in words: [String], from start: Int,
                                           for command: AgentCommand<Model>, acceptGlobalFlags: Bool) -> Int {
        var count = 0
        var afterDoubleDash = false
        var i = start
        while i < words.count {
            let word = words[i]
            if afterDoubleDash {
                count += 1
                i += 1
                continue
            }
            if word == "--" {
                afterDoubleDash = true
                i += 1
                continue
            }
            if acceptGlobalFlags, ["--json", "--no-launch", "--help", "-h"].contains(word) {
                i += 1
                continue
            }
            if word.hasPrefix("--") {
                if word.contains("=") {
                    i += 1
                } else {
                    let name = String(word.dropFirst(2))
                    if name == "yes", command.destructive {
                        i += 1
                    } else if let param = command.params.first(where: { $0.name == name }), param.kind != .boolean {
                        i += 2
                    } else {
                        i += 1
                    }
                }
            } else {
                count += 1
                i += 1
            }
        }
        return count
    }

    /// The values checked against the command's params, the same way from the command line, from MCP, and in the
    /// router: no unknown name, `yes` only for a destructive command, every required one present, whole numbers and
    /// booleans readable. Throws a `usage` error that says what to fix.
    @discardableResult
    public func validate(_ values: [String: String], for command: AgentCommand<Model>) throws -> [String: String] {
        for name in values.keys.sorted() where !(name == "yes" && command.destructive) {
            guard command.params.contains(where: { $0.name == name }) else {
                throw AgentError.usage("\(command.name) has no option --\(name). Run `\(self.command) \(command.name) --help`")
            }
        }
        if let yes = values["yes"], command.destructive, !Self.isBoolean(yes) {
            throw AgentError.usage("--yes must be true or false, not \"\(yes)\"")
        }
        for param in command.params {
            guard let value = values[param.name] else {
                if param.required {
                    throw AgentError.usage("missing \(param.positional ? "<\(param.name)>" : "--\(param.name)"). Example: \(command.example)")
                }
                continue
            }
            switch param.kind {
            case .integer where Int(value) == nil:
                throw AgentError.usage("\(param.positional ? "<\(param.name)>" : "--\(param.name)") must be a whole number, not \"\(value)\"")
            case .boolean where !Self.isBoolean(value):
                throw AgentError.usage("\(param.positional ? "<\(param.name)>" : "--\(param.name)") must be true or false, not \"\(value)\"")
            default:
                break
            }
        }
        return values
    }

    /// What AgentArgs.bool reads.
    private static func isBoolean(_ value: String) -> Bool {
        ["", "true", "yes", "1", "false", "no", "0"].contains(value.lowercased())
    }

    // MARK: Help

    func help(_ words: [String], json: Bool) -> String {
        if json { return JSON.string(["commands": commands.map(schema)]) }
        if let command = command(named: words.joined(separator: " ")) { return usage(command) }
        var lines = ["\(command): \(tagline) Every command takes --json.", ""]
        let width = ((commands.map(\.name.count) + verbs.map(\.name.count)).max() ?? 0) + 2
        for command in commands {
            lines.append("  " + command.name.padding(toLength: width, withPad: " ", startingAt: 0) + command.summary)
        }
        if !verbs.isEmpty { lines.append("") }
        for verb in verbs {
            lines.append("  " + verb.name.padding(toLength: width, withPad: " ", startingAt: 0) + verb.summary)
        }
        lines += ["", "More: \(command) help <command>, \(command) help --json (every command as a schema), \(command) completions <zsh|bash|fish>.",
                  "Exit codes: 0 ok, 1 error, 2 usage, 3 not found, 4 app not running, 5 access off, 6 locked."]
        return lines.joined(separator: "\n")
    }

    public func usage(_ command: AgentCommand<Model>) -> String {
        let synopsis = command.params.map { param in
            let shown = param.positional ? "<\(param.name)>"
                : param.kind == .boolean ? "--\(param.name)" : "--\(param.name) <\(param.kind.rawValue)>"
            return " " + (param.required ? shown : "[\(shown)]")
        }.joined() + (command.destructive ? " [--yes]" : "")
        var lines = ["\(command.summary)", "", "  \(self.command) \(command.name)" + synopsis]
        let labels = command.params.map { $0.positional ? $0.name : "--" + $0.name }
            + (command.destructive ? ["--yes"] : [])
        let width = max(14, (labels.map(\.count).max() ?? 0) + 2)
        if !command.params.isEmpty || command.destructive { lines.append("") }
        for param in command.params {
            let label = param.positional ? param.name : "--" + param.name
            lines.append("  " + label.padding(toLength: width, withPad: " ", startingAt: 0) + param.help)
        }
        if command.destructive {
            lines.append("  " + "--yes".padding(toLength: width, withPad: " ", startingAt: 0)
                + "do it. Without --yes it only shows what it would change")
        }
        lines += ["", "Example: \(command.example)"]
        return lines.joined(separator: "\n")
    }

    /// A command as JSON Schema, for `help --json` and MCP's tool list.
    public func schema(_ command: AgentCommand<Model>) -> JSONObject {
        var properties: JSONObject = [:]
        for param in command.params {
            properties[param.name] = ["type": param.kind.rawValue, "description": param.help]
        }
        if command.destructive {
            properties["yes"] = ["type": "boolean", "description": "Do it. Without yes it only shows what it would change."]
        }
        return ["name": command.name, "description": command.summary + " Example: " + command.example,
                "readOnly": command.readOnly, "destructive": command.destructive,
                "inputSchema": ["type": "object", "properties": properties,
                                "required": command.params.filter(\.required).map(\.name)]]
    }

    // MARK: Plain output

    /// Short plain lines for people. Agents use --json.
    func plain(_ result: Any) -> String {
        guard let object = result as? JSONObject else { return "\(result)" }
        // Text meant to be pasted, like release notes or help, prints as it is.
        if let markdown = object["markdown"] as? String { return markdown }
        // A list: one line per item.
        for key in listKeys ?? object.keys.sorted() {
            if let items = object[key] as? [JSONObject] {
                return items.isEmpty ? "(none)" : items.map(line).joined(separator: "\n")
            }
        }
        // One record: its fields on one line, then each nested list under its name.
        var lines = [line(object.filter { !($0.value is [JSONObject]) })]
        for (key, value) in object.filter({ $0.value is [JSONObject] }).sorted(by: { $0.key < $1.key }) {
            let items = value as? [JSONObject] ?? []
            lines.append("\(key):" + (items.isEmpty ? " (none)" : ""))
            lines += items.map { "  " + line($0) }
        }
        return lines.joined(separator: "\n")
    }

    func line(_ object: JSONObject) -> String {
        object.keys.sorted { a, b in
            (leadingKeys.firstIndex(of: a) ?? leadingKeys.count, a) < (leadingKeys.firstIndex(of: b) ?? leadingKeys.count, b)
        }
        .map { key in
            let value = object[key]
            // JSON booleans arrive as NSNumber; show them as yes and no.
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                return "\(key): \(number.boolValue ? "yes" : "no")"
            }
            if let value, value is JSONObject || value is [Any] { return "\(key): \(JSON.string(value))" }
            return "\(key): \(value.map { "\($0)" } ?? "")"
        }
        .joined(separator: "  ")
    }
}
