# AgentKit

The local command line and MCP server my Mac apps share: the app binary as its own CLI, one list of commands read by
the CLI, help and MCP, and a Unix socket only this user can open. Used by Thimble and BenchLog. A change here reaches
every app at its next package update, so keep the API stable and additive.

Shared rules for how every project is laid out and named:
@~/.claude/project-layout.md

## Layout

- `Sources/AgentKit/` Foundation and Darwin only, macOS only:
  - `AgentCommand.swift`: `AgentCommand`, `AgentArgs`, `AgentError` and its exit codes, `JSON`, `AgentBinary`.
  - `AgentApp.swift`: one app's definition.
  - `AgentCLI.swift`: parsing, help, schemas, plain output.
  - `AgentCompletions.swift`: automatic `zsh`, `bash`, and `fish` shell completion generation.
  - `AgentMCP.swift`: the MCP server over stdin and stdout.
  - `AgentRouter.swift`: sync and async requests run in the app, behind its gate and validation.
  - `AgentSocket.swift`: client side, framing, timeouts, and opening the app.
  - `AgentSocketListener.swift`: server listener and bounded concurrent worker pool.
- `Tests/AgentKitTests/` Swift Testing, with a real socket in /tmp.

## Rules

- Never a network port. The socket is mode 0600 before it listens (chmod between bind and listen, never the
  process umask, which every thread shares) and checks the caller's user id.
- The gate runs before every command, so an app's access switch and lock can't be forgotten by one command.
- Values from outside (a socket request, an MCP call) go through `AgentArgs.strings(from:)` and `validate`; never a
  cast that empties them all when one value has another type.
- An MCP tool name is `toolName(for:)` and is looked up with `command(forTool:)`, never decoded.
- How long a caller waits is `AgentCommand.timeout` or `AgentApp.timeout`; running out is a `timeout` error.
- Only a test run (`APP_STORE`) may open a second copy of the app; a Release build turns test switches off.
- Add a test for every change. `swift build && swift test` pass with no warnings, then CI on macOS.
- Release: tag `x.y.z` and push the tag; apps use `from:`.

## Git

Commit after each working change, with a message that says what an app can now do.
