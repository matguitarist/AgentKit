import Foundation

public typealias JSONObject = [String: Any]

/// One thing an agent can do in the app. Name it "<noun> <verb>": "tasks add". The command line, its help, and the
/// MCP tools all read the same list, so a command added once shows everywhere.
public struct AgentCommand<Model>: Sendable {
    public struct Param: Sendable {
        public enum Kind: String, Sendable { case string, integer, boolean }
        public var name: String
        public var kind: Kind
        public var required: Bool
        /// Given without its --name, right after the command: `tasks show 3f2a`.
        public var positional: Bool
        public var help: String

        public init(name: String, kind: Kind = .string, required: Bool = false, positional: Bool = false, help: String) {
            self.name = name
            self.kind = kind
            self.required = required
            self.positional = positional
            self.help = help
        }
    }

    public var name: String
    public var summary: String
    public var params: [Param]
    public var example: String
    /// Only reads. Agents may run it without asking.
    public var readOnly: Bool
    /// Removes data or cannot be undone. Without --yes it only reports what it would do.
    public var destructive: Bool
    /// How long the command line and MCP wait for the app's answer, in seconds. nil: the app's `timeout` (30 s by
    /// default). 0 waits as long as it takes. Give a longer one to an export, an import or a sync.
    public var timeout: TimeInterval?
    /// Runs inside the app, on the main actor, with its model, like a button in the window.
    public var run: @MainActor @Sendable (AgentArgs, Model) throws -> Any
    /// Optional async handler so long-running commands can `await` without freezing the app's UI.
    public var runAsync: (@MainActor @Sendable (AgentArgs, Model) async throws -> Any)?

    public init(name: String, summary: String, params: [Param] = [], example: String, readOnly: Bool = false,
                destructive: Bool = false, timeout: TimeInterval? = nil,
                run: @escaping @MainActor @Sendable (AgentArgs, Model) throws -> Any) {
        self.name = name
        self.summary = summary
        self.params = params
        self.example = example
        self.readOnly = readOnly
        self.destructive = destructive
        self.timeout = timeout
        self.run = run
        self.runAsync = nil
    }

    @_disfavoredOverload
    public init(name: String, summary: String, params: [Param] = [], example: String, readOnly: Bool = false,
                destructive: Bool = false, timeout: TimeInterval? = nil,
                runAsync: @escaping @MainActor @Sendable (AgentArgs, Model) async throws -> Any) {
        self.name = name
        self.summary = summary
        self.params = params
        self.example = example
        self.readOnly = readOnly
        self.destructive = destructive
        self.timeout = timeout
        self.run = { _, _ in
            throw AgentError.invalid("command \"\(name)\" is async and must be run asynchronously")
        }
        self.runAsync = runAsync
    }

    /// The command's words: ["tasks", "add"].
    var words: [String] { name.split(separator: " ").map(String.init) }
}

/// The values a command was called with, checked against its params.
public struct AgentArgs: Sendable {
    public var values: [String: String]
    /// The params given without their --name (`tasks show 3f2a`), so a message names them `<id>`, not `--id`. The
    /// router fills it from the command.
    public var positional: Set<String>

    public init(values: [String: String], positional: Set<String> = []) {
        self.values = values
        self.positional = positional
    }

    public func string(_ name: String) -> String? { values[name] }

    public func required(_ name: String) throws -> String {
        guard let value = values[name], !value.isEmpty else { throw AgentError.usage("missing \(label(name))") }
        return value
    }

    public func int(_ name: String, default fallback: Int) throws -> Int {
        guard let raw = values[name] else { return fallback }
        guard let value = Int(raw) else { throw AgentError.usage("\(label(name)) must be a whole number, not \"\(raw)\"") }
        return value
    }

    public func bool(_ name: String) throws -> Bool? {
        guard let raw = values[name] else { return nil }
        switch raw.lowercased() {
        case "", "true", "yes", "1": return true
        case "false", "no", "0": return false
        default: throw AgentError.usage("\(label(name)) must be true or false, not \"\(raw)\"")
        }
    }

    /// The values of a request or an MCP call as strings: a string as it is, a boolean as true or false, a number as
    /// written, null left out. A list or an object is a `usage` error naming it, never dropped or sent as text.
    public static func strings(from arguments: Any?) throws -> [String: String] {
        guard let arguments, !(arguments is NSNull) else { return [:] }
        guard let object = arguments as? JSONObject else { throw AgentError.usage("the arguments must be an object of names and values") }
        var values: [String: String] = [:]
        for (name, value) in object {
            switch value {
            case is NSNull:
                continue
            case let string as String:
                values[name] = string
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
                values[name] = number.boolValue ? "true" : "false"
            case let number as NSNumber:
                values[name] = number.stringValue
            default:
                throw AgentError.usage("--\(name) must be a string, a number or true or false, not \(value is [Any] ? "a list" : "an object")")
            }
        }
        return values
    }

    /// How a message names a param: `<id>` for a positional one, `--title` for an option.
    public func label(_ name: String) -> String {
        positional.contains(name) ? "<\(name)>" : "--\(name)"
    }

    /// --yes was given: a destructive command may act.
    public var confirmed: Bool { (try? bool("yes")) == true }
}

/// An error with a stable code an agent can branch on, a message that says how to fix it, and the exit code the
/// command line returns.
public struct AgentError: Error, Sendable {
    public var code: String
    public var message: String
    public var exit: Int32

    public init(code: String, message: String, exit: Int32) {
        self.code = code
        self.message = message
        self.exit = exit
    }

    public static func usage(_ message: String) -> AgentError { AgentError(code: "usage", message: message, exit: 2) }
    public static func notFound(_ message: String) -> AgentError { AgentError(code: "not_found", message: message, exit: 3) }
    public static func invalid(_ message: String) -> AgentError { AgentError(code: "invalid", message: message, exit: 1) }
    public static func unavailable(_ message: String) -> AgentError { AgentError(code: "app_unavailable", message: message, exit: 4) }
    /// The owner hasn't turned command-line access on. Say where the switch is.
    public static func turnedOff(_ message: String) -> AgentError { AgentError(code: "turned_off", message: message, exit: 5) }
    /// The app is locked. Only the owner can unlock it, in its window.
    public static func locked(_ message: String) -> AgentError { AgentError(code: "locked", message: message, exit: 6) }
    /// The app took longer than the command's timeout to answer. It may still finish the command.
    public static func timedOut(_ message: String) -> AgentError { AgentError(code: "timeout", message: message, exit: 1) }

    /// The exit code for an error code that came back from the app.
    public static func exitCode(for code: String) -> Int32 {
        ["usage": 2, "not_found": 3, "app_unavailable": 4, "turned_off": 5, "locked": 6][code] ?? 1
    }

    public var json: JSONObject { ["ok": false, "error": ["code": code, "message": message]] }
}

public enum JSON {
    /// The value as JSON, or `{}` when it isn't JSON. A command's result is checked with `encode` first, so this is
    /// for values made of dictionaries, arrays, strings, numbers, booleans and NSNull.
    public static func data(_ object: Any) -> Data {
        (try? encode(object)) ?? Data("{}".utf8)
    }

    /// The value as JSON, a bare string or number included, or an `invalid` error naming the first part that isn't
    /// JSON (a Date, URL, UUID, a struct). JSONSerialization raises an Objective-C exception for those, which no
    /// `try` catches, so it is never called before `isValid`.
    public static func encode(_ object: Any) throws -> Data {
        guard isValid(object) else { throw notJSON(object) }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }

    /// The value can be written as JSON: dictionaries with string keys, arrays, strings, finite numbers, booleans,
    /// NSNull, also alone at the top.
    public static func isValid(_ object: Any) -> Bool {
        // Wrapped in an array, a bare string or number is checked like any element.
        JSONSerialization.isValidJSONObject([object])
    }

    /// The error for a value that isn't JSON, naming its first bad part: "tasks show: result.due (a Date) is not JSON".
    static func notJSON(_ object: Any, from command: String? = nil) -> AgentError {
        AgentError.invalid((command.map { "\($0): " } ?? "") + "\(problem(in: object, at: "result") ?? "the result") is not JSON. "
            + "Return dictionaries, arrays, strings, numbers and booleans: JSON.date(_:) for a date, .path for a URL, .uuidString for a UUID")
    }

    /// Where the first value that isn't JSON sits, and its type: "result.due (a Date)".
    static func problem(in object: Any, at path: String) -> String? {
        if let dictionary = object as? [String: Any] {
            for key in dictionary.keys.sorted() {
                if let found = problem(in: dictionary[key]!, at: path + "." + key) { return found }
            }
            return nil
        }
        if let array = object as? [Any] {
            for (index, element) in array.enumerated() {
                if let found = problem(in: element, at: path + "[\(index)]") { return found }
            }
            return nil
        }
        return isValid(object) ? nil : "\(path) (a \(type(of: object)))"
    }

    public static func string(_ object: Any) -> String {
        String(decoding: data(object), as: UTF8.self)
    }

    public static func date(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    /// The day alone, for what a person plans by day.
    public static func day(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    }
}

public enum AgentBinary {
    /// The app's binary, with the ~/.local/bin link followed. Cached once per process; run from PATH, argv[0] is
    /// only the command's name, so ask the system for the full path.
    public static let url: URL = {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size))
        let path = _NSGetExecutablePath(&buffer, &size) == 0
            ? String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            : CommandLine.arguments[0]
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }()

    /// The .app the binary is in, or nil when it runs outside one (a test, `swift run`).
    public static let bundle: URL? = {
        let bundle = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return bundle.pathExtension == "app" ? bundle : nil
    }()
}

/// Deterministic 64-bit FNV-1a hash as lowercase hex, shared by fallback socket paths and long MCP tool names.
enum StableHash {
    static func hex(_ string: String, length: Int = 16) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        let full = String(hash, radix: 16)
        let padded = String(repeating: "0", count: max(0, 16 - full.count)) + full
        return String(padded.prefix(length))
    }
}
