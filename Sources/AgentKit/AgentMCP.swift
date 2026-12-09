import Foundation

/// A small MCP server over stdin and stdout (JSON-RPC, one message per line). Every command becomes a tool
/// ("tasks add" -> "tasks_add", "tasks mark_done" -> "tasks_mark__done"), and each call goes to the running app, like the command line. Register it once:
///   claude mcp add --scope user <command> -- <App>.app/Contents/MacOS/<App> mcp
extension AgentApp {
    public func serveMCP() {
        serveMCP(read: { readLine(strippingNewline: true) },
                 write: { print($0); fflush(stdout) },
                 send: { try socket.send($0, launch: $1, timeout: $2) })
    }

    /// The server with its input, output, and the way to the app given, for tests.
    func serveMCP(read: () -> String?, write: (String) -> Void, send: Send) {
        while let line = read() {
            if let reply = answer(line, send: send) { write(reply) }
        }
    }

    /// The answer to one message, or nil for a notification (no id) or a line that isn't JSON.
    func answer(_ line: String, send: (Data, Bool) throws -> Data) -> String? {
        answer(line, send: { request, launch, _ in try send(request, launch) })
    }

    /// The answer to one message, with the way to the app given.
    func answer(_ line: String, send: Send) -> String? {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSONObject,
              let id = message["id"] else { return nil }
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? JSONObject ?? [:]
        var reply: JSONObject = ["jsonrpc": "2.0", "id": id]
        switch method {
        case "initialize":
            reply["result"] = [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": [:] as JSONObject],
                "serverInfo": ["name": command, "version": "1.0"],
                "instructions": mcpInstructions,
            ] as JSONObject
        case "ping":
            reply["result"] = [:] as JSONObject
        case "tools/list":
            reply["result"] = ["tools": commands.map(tool)]
        case "tools/call":
            reply["result"] = call(params, send: send)
        default:
            reply["error"] = ["code": -32601, "message": "unknown method \(method)"] as JSONObject
        }
        return JSON.string(reply)
    }

    /// The command's MCP tool name: each space an `_`, each `_` doubled, so no two commands share a name and the
    /// name leads back to its command: "tasks add" is "tasks_add", "tasks mark_done" is "tasks_mark__done".
    public func toolName(for command: AgentCommand<Model>) -> String {
        command.name.replacingOccurrences(of: "_", with: "__").replacingOccurrences(of: " ", with: "_")
    }

    /// The command an MCP tool name stands for.
    public func command(forTool name: String) -> AgentCommand<Model>? {
        commands.first { toolName(for: $0) == name }
    }

    private func tool(_ command: AgentCommand<Model>) -> JSONObject {
        var schema = schema(command)
        schema["name"] = toolName(for: command)
        schema["annotations"] = ["readOnlyHint": command.readOnly, "destructiveHint": command.destructive]
        schema["readOnly"] = nil
        schema["destructive"] = nil
        return schema
    }

    private func call(_ params: JSONObject, send: Send) -> JSONObject {
        let tool = params["name"] as? String ?? ""
        do {
            var arguments = try AgentArgs.strings(from: params["arguments"])
            guard let command = command(forTool: tool) else { throw AgentError.usage("unknown tool \(tool)") }
            let name = command.name
            // The same check as the command line's, before prepare and before the app.
            try validate(arguments, for: command)
            // stdin is the protocol here, so a file comes by its path.
            if let prepare { arguments = try prepare(name, arguments, false) }
            let reply = try send(JSON.data(["command": name, "args": arguments]), true, timeout(for: command))
            let object = (try? JSONSerialization.jsonObject(with: reply) as? JSONObject) ?? [:]
            let ok = object["ok"] as? Bool == true
            return ["content": [["type": "text", "text": JSON.string(ok ? object["result"] ?? [:] : object["error"] ?? [:])]],
                    "isError": !ok]
        } catch let error as AgentError {
            return ["content": [["type": "text", "text": JSON.string(error.json)]], "isError": true]
        } catch {
            return ["content": [["type": "text", "text": error.localizedDescription]], "isError": true]
        }
    }
}
