import Foundation

/// Everything the command line, the MCP server, and the router need to know about one app.
///
///     let agent = AgentApp<AppModel>(name: "BenchLog", command: "benchlog",
///                                    tagline: "drive BenchLog from the shell.",
///                                    commands: AgentCommands.all, socket: AgentSocket(path: ...))
public struct AgentApp<Model>: Sendable {
    /// Something the command line does without the app, such as `thimble usage-hook`.
    public struct Verb: Sendable {
        public var name: String
        public var summary: String
        public var run: @Sendable ([String]) -> Int32

        public init(name: String, summary: String, run: @escaping @Sendable ([String]) -> Int32) {
            self.name = name
            self.summary = summary
            self.run = run
        }
    }

    /// The app's name in messages: "Thimble is not running".
    public var name: String
    /// The command's name: "thimble".
    public var command: String
    /// The first line of `help`, after "<command>: ".
    public var tagline: String
    /// What an MCP client reads about the tools.
    public var mcpInstructions: String
    public var commands: [AgentCommand<Model>] {
        didSet { rebuildIndexes() }
    }
    public var socket: AgentSocket
    public var verbs: [Verb]
    /// Changes the values before they're sent, on the command line (`stdin` true) and in MCP (false): read a file
    /// the app's sandbox can't, or stdin.
    public var prepare: (@Sendable (_ command: String, _ values: [String: String], _ stdin: Bool) throws -> [String: String])?
    /// Fields that come first on a line of plain output, in this order.
    public var leadingKeys: [String]
    /// The lists a plain output shows one item per line. nil: the first list in the result. A result with none of
    /// them prints as one record, with each nested list under its name.
    public var listKeys: [String]?
    /// How long the command line and MCP wait for an answer, in seconds, for a command that sets no `timeout` of its
    /// own. 0 waits as long as it takes.
    public var timeout: TimeInterval
    /// Optional explicit app version reported by `--version` and MCP `initialize`. Defaults to the app bundle's
    /// `CFBundleShortVersionString`, or `"1.0"`.
    public var appVersion: String?

    private var commandsByName: [String: AgentCommand<Model>] = [:]
    private var commandsByToolName: [String: AgentCommand<Model>] = [:]

    public init(name: String, command: String, tagline: String? = nil, mcpInstructions: String? = nil,
                commands: [AgentCommand<Model>], socket: AgentSocket, verbs: [Verb] = [],
                prepare: (@Sendable (String, [String: String], Bool) throws -> [String: String])? = nil,
                leadingKeys: [String] = ["id", "title", "name"], listKeys: [String]? = nil,
                timeout: TimeInterval = AgentSocket.defaultTimeout,
                appVersion: String? = nil) {
        self.name = name
        self.command = command
        self.tagline = tagline ?? "drive \(name) from the shell."
        self.mcpInstructions = mcpInstructions
            ?? "Tools that drive the \(name) app on this Mac. Destructive tools only report what they would change unless yes is true."
        self.commands = commands
        self.socket = socket
        self.verbs = verbs
        self.prepare = prepare
        self.leadingKeys = leadingKeys
        self.listKeys = listKeys
        self.timeout = timeout
        self.appVersion = appVersion
        rebuildIndexes()
    }

    private mutating func rebuildIndexes() {
        var byName: [String: AgentCommand<Model>] = [:]
        var byTool: [String: AgentCommand<Model>] = [:]
        byName.reserveCapacity(commands.count)
        byTool.reserveCapacity(commands.count)
        for command in commands {
            if byName[command.name] == nil { byName[command.name] = command }
            let tool = Self.sanitizedToolName(for: command.name)
            if byTool[tool] == nil { byTool[tool] = command }
        }
        commandsByName = byName
        commandsByToolName = byTool
    }

    /// How long to wait for this command's answer: its own timeout, else the app's.
    public func timeout(for command: AgentCommand<Model>) -> TimeInterval {
        command.timeout ?? timeout
    }

    /// The resolved app version: explicit `appVersion`, else the bundle's Info.plist short version, else `"1.0"`.
    public var resolvedVersion: String {
        if let appVersion, !appVersion.isEmpty { return appVersion }
        // Through a ~/.local/bin symlink Bundle.main may not find Info.plist, so follow the link first.
        let plist = AgentBinary.url.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Info.plist")
        if let version = NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String, !version.isEmpty {
            return version
        }
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !version.isEmpty {
            return version
        }
        return "1.0"
    }

    /// The way to the app: a request, whether to open the app, and how long to wait.
    typealias Send = (_ request: Data, _ launch: Bool, _ timeout: TimeInterval) throws -> Data

    /// The command a name stands for (O(1) lookup).
    public func command(named name: String) -> AgentCommand<Model>? {
        commandsByName[name]
    }

    /// The command an MCP tool name stands for (O(1) lookup).
    public func command(forTool name: String) -> AgentCommand<Model>? {
        commandsByToolName[name]
    }

    /// Decodes a reply from the app, returning its result or throwing its `AgentError`.
    func decodeReply(_ reply: Data) throws -> Any {
        guard !reply.isEmpty else {
            throw AgentError.invalid("the app sent no answer")
        }
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? JSONObject,
              let ok = object["ok"] as? Bool else {
            throw AgentError.invalid("the app sent an invalid answer")
        }
        if ok { return object["result"] ?? [:] }
        let error = object["error"] as? JSONObject ?? [:]
        let code = error["code"] as? String ?? "error"
        throw AgentError(code: code, message: error["message"] as? String ?? "unknown error", exit: AgentError.exitCode(for: code))
    }
}
