import Foundation

/// The app binary is also its command line. With a command after it, it runs that command against the running app
/// and exits; without one, it opens the app.
///   <command> help                         every command, with examples
///   <command> tasks add --title "Milk"     run one command
///   <command> tasks list --json            one JSON object on stdout (--json and --no-launch go anywhere)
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
        // Our own flags go anywhere, first included: `--json tasks list`.
        let json = arguments.contains("--json")
        let launch = !arguments.contains("--no-launch")
        var words = arguments.filter { $0 != "--json" && $0 != "--no-launch" }
        if words.isEmpty { words = ["help"] }
        // macOS and Xcode pass flags like -NSDocumentRevisionsDebugMode. Not ours.
        guard let first = words.first, !first.hasPrefix("-") || ["--help", "-h", "--version"].contains(first) else { return nil }
        do {
            switch first {
            case "help", "--help", "-h":
                out(help(Array(words.dropFirst()), json: json))
                return 0
            case "--version", "version":
                out(json ? JSON.string(["version": version]) : "\(command) \(version)")
                return 0
            case "mcp":
                serveMCP()
                return 0
            default:
                if let verb = verbs.first(where: { $0.name == first }) { return verb.run(Array(words.dropFirst())) }
                let result = try perform(words, launch: launch, send: send)
                out(json ? JSON.string(result) : plain(result))
                return 0
            }
        } catch let error as AgentError {
            json ? out(JSON.string(error.json)) : err("\(command): \(error.message)")
            return error.exit
        } catch {
            let error = AgentError.invalid(error.localizedDescription)
            json ? out(JSON.string(error.json)) : err("\(command): \(error.message)")
            return 1
        }
    }

    /// The app's version. Through the ~/.local/bin link Bundle.main can't find Info.plist, so follow the link.
    private var version: String {
        let plist = AgentBinary.url.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Info.plist")
        return NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    /// Sends one command to the app and returns its result, or throws its error.
    func perform(_ words: [String], launch: Bool = true, send: Send) throws -> Any {
        // The longest command name that matches the first words: "tasks add" over "tasks".
        guard let command = commands
            .filter({ words.starts(with: $0.words) })
            .max(by: { $0.words.count < $1.words.count }) else {
            throw AgentError.usage("unknown command \"\(words.prefix(2).joined(separator: " "))\". Run `\(self.command) help`")
        }
        var rest = Array(words.dropFirst(command.words.count))
        if rest.contains("--help") || rest.contains("-h") { return ["markdown": usage(command)] }
        let launch = launch && !rest.contains("--no-launch")
        rest.removeAll { $0 == "--no-launch" }
        var values = try parse(rest, for: command)
        if let prepare { values = try prepare(command.name, values, true) }
        return try result(of: send(JSON.data(["command": command.name, "args": values]), launch, timeout(for: command)))
    }

    /// The result in an answer from the app, or its error thrown.
    func result(of reply: Data) throws -> Any {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? JSONObject else {
            throw AgentError.invalid("the app sent no answer")
        }
        if object["ok"] as? Bool == true { return object["result"] ?? [:] }
        let error = object["error"] as? JSONObject ?? [:]
        let code = error["code"] as? String ?? "error"
        throw AgentError(code: code, message: error["message"] as? String ?? "unknown error", exit: AgentError.exitCode(for: code))
    }

    /// --name value, --flag, and positional values, checked against the command's params.
    public func parse(_ words: [String], for command: AgentCommand<Model>) throws -> [String: String] {
        var values: [String: String] = [:]
        var positional = command.params.filter(\.positional)
        var index = 0
        while index < words.count {
            let word = words[index]
            if word.hasPrefix("--") {
                let name = String(word.dropFirst(2))
                if name == "yes", command.destructive {
                    values["yes"] = "true"
                    index += 1
                    continue
                }
                guard let param = command.params.first(where: { $0.name == name }) else {
                    throw AgentError.usage("\(command.name) has no option --\(name). Run `\(self.command) \(command.name) --help`")
                }
                let next = index + 1 < words.count ? words[index + 1] : nil
                                // A boolean takes the next word only when it reads as one, 1 and 0 included: `--starred 0`.
                if param.kind == .boolean, next.map({ $0.isEmpty || !Self.isBoolean($0) }) ?? true {
                    values[name] = "true"
                    index += 1
                } else {
                    guard let next else { throw AgentError.usage("--\(name) needs a value") }
                    values[name] = next
                    index += 2
                }
            } else {
                guard !positional.isEmpty else {
                    throw AgentError.usage("unexpected \"\(word)\". Run `\(self.command) \(command.name) --help`")
                }
                values[positional.removeFirst().name] = word
                index += 1
            }
        }
        return try validate(values, for: command)
    }

    /// The values checked against the command's params, the same way from the command line and from MCP: no unknown
    /// name, `yes` only for a destructive command, every required one present, whole numbers and booleans readable.
    /// Throws a `usage` error that says what to fix.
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
        lines += ["", "More: \(command) help <command>, \(command) help --json (every command as a schema).",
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
        if !command.params.isEmpty { lines.append("") }
        for param in command.params {
            lines.append("  " + (param.positional ? param.name : "--" + param.name).padding(toLength: 14, withPad: " ", startingAt: 0) + param.help)
        }
        if command.destructive { lines.append("  --yes         do it. Without --yes it only shows what it would change") }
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
