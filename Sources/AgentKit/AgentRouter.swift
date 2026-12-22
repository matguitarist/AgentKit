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
    private let aroundAsync: (@MainActor (Model, () async throws -> Any) async throws -> Any)?

    /// - Parameters:
    ///   - model: the app's model, or nil while it starts.
    ///   - gate: throws to refuse a command: access turned off, the app locked.
    ///   - around: wraps each synchronous run, to mark the changes as the command line's in an activity log.
    ///   - aroundAsync: optional wrapper for async commands.
    public init(app: AgentApp<Model>, model: @escaping @MainActor () -> Model?,
                gate: @escaping @MainActor (AgentCommand<Model>, Model) throws -> Void = { _, _ in },
                around: @escaping @MainActor (Model, () throws -> Any) throws -> Any = { _, run in try run() },
                aroundAsync: (@MainActor (Model, () async throws -> Any) async throws -> Any)? = nil) {
        self.app = app
        self.model = model
        self.gate = gate
        self.around = around
        self.aroundAsync = aroundAsync
    }

    deinit {
        app.socket.stopListening()
    }

    /// Starts listening on the app's socket. Returns false when it couldn't (another copy listens, a bad path).
    @discardableResult
    public func listen() -> Bool {
        let appName = app.name
        return app.socket.listenAsync { [weak self] request in
            guard let self else {
                return JSON.data(AgentError.unavailable("\(appName) is not running").json)
            }
            return await self.handleAsync(request)
        }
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
            let (command, model, args) = try prepare(request)
            guard command.runAsync == nil else {
                throw AgentError.invalid("command \"\(command.name)\" is async and must be run with handleAsync")
            }
            let result = try around(model) { try command.run(args, model) }
            // Checked here: a Date or a struct would raise an exception in JSONSerialization and end the app.
            guard JSON.isValid(result) else { throw JSON.notJSON(result, from: command.name) }
            reply = ["ok": true, "result": result]
        } catch let error as AgentError {
            reply = error.json
        } catch {
            reply = AgentError.invalid(error.localizedDescription).json
        }
        return JSON.data(reply)
    }

    /// Asynchronous counterpart to `handle(_:)`: runs both synchronous and async `AgentCommand` handlers.
    public func handleAsync(_ request: Data) async -> Data {
        let reply: JSONObject
        do {
            let (command, model, args) = try prepare(request)
            let result: Any
            if let runAsync = command.runAsync {
                if let aroundAsync {
                    result = try await aroundAsync(model) { try await runAsync(args, model) }
                } else {
                    result = try await runAsync(args, model)
                }
            } else {
                result = try around(model) { try command.run(args, model) }
            }
            guard JSON.isValid(result) else { throw JSON.notJSON(result, from: command.name) }
            reply = ["ok": true, "result": result]
        } catch let error as AgentError {
            reply = error.json
        } catch {
            reply = AgentError.invalid(error.localizedDescription).json
        }
        return JSON.data(reply)
    }

    private func prepare(_ request: Data) throws -> (AgentCommand<Model>, Model, AgentArgs) {
        guard let object = try? JSONSerialization.jsonObject(with: request) as? JSONObject,
              let name = object["command"] as? String else { throw AgentError.usage("bad request") }
        guard let command = app.command(named: name) else {
            throw AgentError.usage("unknown command \"\(name)\". Run `\(app.command) help`")
        }
        guard let model = model() else { throw AgentError.unavailable("the app is still starting. Try again") }
        try gate(command, model)
        // Enforce validation at the server trust boundary so direct socket callers or prepare hooks can't bypass it.
        let rawValues = try AgentArgs.strings(from: object["args"])
        let values = try app.validate(rawValues, for: command)
        let args = AgentArgs(values: values,
                             positional: Set(command.params.filter(\.positional).map(\.name)))
        return (command, model, args)
    }
}
