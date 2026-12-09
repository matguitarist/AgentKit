# AgentKit

> [Version française](README.fr.md)

The local command line and MCP server my Mac apps share. It gathers Thimble's and BenchLog's `Agent/` folders and the
`claude-tools` template. The app's binary is its command line: a command goes through a Unix socket only this user can
open, never a network port, and runs inside the app on the main actor, like a button in its window.

- **AgentCommand**: one thing an agent can do, `"<noun> <verb>"`, with its params, example, and whether it only reads
  or is destructive (then it only reports without `--yes`). The command line, `help`, `help --json` and the MCP
  tools all read the same list.
- **AgentApp**: the app's name, command, commands, socket, extra verbs that need no app, a `prepare` hook.
  `runIfRequested()` is the command line, `serveMCP()` the MCP server.
- **AgentRouter**: runs requests inside the app, after a `gate` (access off, app locked) that no command can forget,
  and inside an `around` (mark changes as the command line's).
- **AgentSocket**: the socket. Created mode 0600, checks the caller's user id, left alone when another copy already
  listens on it (`listen` returns false), stopped with `stopListening()` (also on the router). It opens the app in
  the background when it's closed, and only a test run (`APP_STORE`) may open a second copy.
- **JSON**: `JSON.encode` and `JSON.isValid` check a value before it is written. A command that returns a `Date`, a
  `URL` or a struct gets an `invalid` error naming the field, never a crash; a bare string or number is fine.
- `validate(_:for:)` checks values against a command's params (unknown names, `yes`, required, numbers, booleans).
  The command line and MCP both use it, so an MCP call is refused the same way as the command line.
- `--json` and `--no-launch` go anywhere on the line, first included: `benchlog --json repairs list`.
- Exit codes: 0 ok, 1 error, 2 usage, 3 not found, 4 app not running, 5 access off, 6 locked.

macOS 14 or later. No SwiftUI.

## Add it to an app

```swift
.package(url: "https://github.com/matguitarist/AgentKit", from: "0.1.0"),
// in the app target:
.product(name: "AgentKit", package: "AgentKit"),
```

```swift
import AgentKit

typealias AgentCommand = AgentKit.AgentCommand<AppModel>   // the app's commands keep their old spelling
typealias Args = AgentArgs

enum Agent {
    static let app = AgentApp<AppModel>(
        name: "BenchLog", command: "benchlog",
        commands: AgentCommands.all,
        socket: AgentSocket(path: AgentSocket.standardPath(folder: .applicationSupportDirectory.appending(path: "BenchLog")),
                            appName: "BenchLog"))
}

@main enum Main {
    static func main() {
        if let code = Agent.app.runIfRequested() { exit(code) }   // a command: run it and exit
        BenchLogApp.main()                                          // none: open the app
    }
}

// In the app, once its model exists:
let router = AgentRouter(app: Agent.app, model: { model }) { command, model in
    guard AgentAccess.isOn else { throw AgentError.turnedOff("Turn on … in Settings, under Privacy") }
    guard !model.isLocked || command.name == "status" else { throw AgentError.locked("BenchLog is locked") }
}
router.listen()
```

A Release build that must ignore test switches passes `allowsOverrides: false` to `standardPath` and
`allowsTestCopies: false` to the socket.

Register the MCP server once: `claude mcp add --scope user benchlog -- /Applications/BenchLog.app/Contents/MacOS/BenchLog mcp`.

## Tests

`swift test`: parsing, help and schemas, the router's gate, MCP messages, and a real socket in /tmp (its mode, a
round trip, a path too long).

## License

MIT
