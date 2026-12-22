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

    /// The answer to one message, or nil for a notification (no id) or an empty line.
    func answer(_ line: String, send: (Data, Bool) throws -> Data) -> String? {
        answer(line, send: { request, launch, _ in try send(request, launch) })
    }

    /// The answer to one message, with the way to the app given.
    func answer(_ line: String, send: Send) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed])
        } catch {
            return JSON.string([
                "jsonrpc": "2.0",
                "id": NSNull(),
                "error": ["code": -32700, "message": "Parse error"],
            ] as JSONObject)
        }
        guard let message = parsed as? JSONObject else {
            return JSON.string([
                "jsonrpc": "2.0",
                "id": NSNull(),
                "error": ["code": -32600, "message": "Invalid Request"],
            ] as JSONObject)
        }
        // Notifications omit "id" entirely and receive no response.
        guard let rawID = message["id"] else { return nil }
        // In MCP / JSON-RPC 2.0, null or non-scalar ids are not valid request IDs.
        guard Self.isValidRequestID(rawID) else {
            return JSON.string([
                "jsonrpc": "2.0",
                "id": NSNull(),
                "error": ["code": -32600, "message": "Invalid Request: id must be a string or number"],
            ] as JSONObject)
        }
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? JSONObject ?? [:]
        var reply: JSONObject = ["jsonrpc": "2.0", "id": rawID]
        switch method {
        case "initialize":
            reply["result"] = [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": [:] as JSONObject],
                "serverInfo": ["name": command, "version": resolvedVersion],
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

    private static func isValidRequestID(_ value: Any) -> Bool {
        if value is String { return true }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return true }
        return false
    }

    /// The command's MCP tool name: each space an `_`, each `_` doubled, non-`[a-zA-Z0-9_-]` characters sanitized,
    /// and capped at 64 characters so it is always a valid MCP tool identifier.
    public func toolName(for command: AgentCommand<Model>) -> String {
        Self.sanitizedToolName(for: command.name)
    }

    static func sanitizedToolName(for commandName: String) -> String {
        let encoded = commandName
            .replacingOccurrences(of: "_", with: "__")
            .replacingOccurrences(of: " ", with: "_")
        var sanitized = ""
        sanitized.reserveCapacity(min(encoded.count, 64))
        for scalar in encoded.unicodeScalars {
            let v = scalar.value
            let valid = (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A)      // A-Z
                || (v >= 0x61 && v <= 0x7A)      // a-z
                || v == 0x5F                     // _
                || v == 0x2D                     // -
            sanitized.append(valid ? Character(scalar) : "_")
        }
        if sanitized.isEmpty { return "tool" }
        if sanitized.count <= 64 { return sanitized }
        return String(sanitized.prefix(55)) + "_" + StableHash.hex(commandName, length: 8)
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
            let result = try decodeReply(reply)
            return ["content": [["type": "text", "text": JSON.string(result)]], "isError": false]
        } catch let error as AgentError {
            return ["content": [["type": "text", "text": JSON.string(error.json)]], "isError": true]
        } catch {
            let wrapped = AgentError.invalid(error.localizedDescription)
            return ["content": [["type": "text", "text": JSON.string(wrapped.json)]], "isError": true]
        }
    }
}
