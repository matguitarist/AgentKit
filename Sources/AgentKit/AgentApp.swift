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
    public var commands: [AgentCommand<Model>]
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

    public init(name: String, command: String, tagline: String? = nil, mcpInstructions: String? = nil,
                commands: [AgentCommand<Model>], socket: AgentSocket, verbs: [Verb] = [],
                prepare: (@Sendable (String, [String: String], Bool) throws -> [String: String])? = nil,
                leadingKeys: [String] = ["id", "title", "name"], listKeys: [String]? = nil,
                timeout: TimeInterval = AgentSocket.defaultTimeout) {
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
    }

    /// How long to wait for this command's answer: its own timeout, else the app's.
    public func timeout(for command: AgentCommand<Model>) -> TimeInterval {
        command.timeout ?? timeout
    }

    /// The way to the app: a request, whether to open the app, and how long to wait.
    typealias Send = (_ request: Data, _ launch: Bool, _ timeout: TimeInterval) throws -> Data

    /// The command a name stands for.
    public func command(named name: String) -> AgentCommand<Model>? {
        commands.first { $0.name == name }
    }
}
