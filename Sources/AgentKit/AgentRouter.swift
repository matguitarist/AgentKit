import Foundation

/// Runs requests from the socket inside the app, on the main actor, with its model.
///
///     let router = AgentRouter(app: agent, model: { model }) { command, model in
///         // Asked here, so no command can forget.
///         guard access.isOn else { throw AgentError.turnedOff("Turn on … in Settings") }
///         guard !model.isLocked || command.name == "status" else { throw AgentError.locked("… is locked") }
///     }
///     router.listen()
@MainActor
public final class AgentRouter<Model> {
    public let app: AgentApp<Model>
    private let model: @MainActor () -> Model?
    private let gate: @MainActor (AgentCommand<Model>, Model) throws -> Void
    private let around: @MainActor (Model, () throws -> Any) throws -> Any

    /// - Parameters:
    ///   - model: the app's model, or nil while it starts.
    ///   - gate: throws to refuse a command: access turned off, the app locked.
    ///   - around: wraps each run, to mark the changes as the command line's in an activity log.
    public init(app: AgentApp<Model>, model: @escaping @MainActor () -> Model?,
                gate: @escaping @MainActor (AgentCommand<Model>, Model) throws -> Void = { _, _ in },
                around: @escaping @MainActor (Model, () throws -> Any) throws -> Any = { _, run in try run() }) {
        self.app = app
        self.model = model
        self.gate = gate
        self.around = around
    }

    /// Starts listening on the app's socket. Returns false when it couldn't (another copy listens, a bad path).
    @discardableResult
    public func listen() -> Bool {
        app.socket.listen { [self] request in handle(request) }
    }

    /// Stops listening: the socket's thread ends and its file is removed. Returns false when it wasn't listening.
    @discardableResult
    public func stopListening() -> Bool {
        app.socket.stopListening()
    }

    /// A request is {"command": "tasks add", "args": {"title": "Milk"}}; the reply {"ok": true, "result": …} or
    /// {"ok": false, "error": {"code", "message"}}.
    public func handle(_ request: Data) -> Data {
        let reply: JSONObject
        do {
            guard let object = try? JSONSerialization.jsonObject(with: request) as? JSONObject,
                  let name = object["command"] as? String else { throw AgentError.usage("bad request") }
            guard let command = app.command(named: name) else {
                throw AgentError.usage("unknown command \"\(name)\". Run `\(app.command) help`")
            }
            guard let model = model() else { throw AgentError.unavailable("the app is still starting. Try again") }
            try gate(command, model)
            // Numbers and booleans from a client other than the command line are read as the command line writes them.
            let args = AgentArgs(values: try AgentArgs.strings(from: object["args"]),
                                 positional: Set(command.params.filter(\.positional).map(\.name)))
            let result = try around(model) { try command.run(args, model) }
            // Checked here: a Date or a struct would raise an exception in JSONSerialization and end the app.
            guard JSON.isValid(result) else { throw JSON.notJSON(result, from: name) }
            reply = ["ok": true, "result": result]
        } catch let error as AgentError {
            reply = error.json
        } catch {
            reply = AgentError.invalid(error.localizedDescription).json
        }
        return JSON.data(reply)
    }
}
