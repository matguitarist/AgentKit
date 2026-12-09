# Fix log

## 2026-12-09 A slow command ended in "the app sent no answer"

Symptom: a command that ran longer than 30 seconds in the app (an export, a sync) failed on the command line and in
MCP with "the app sent no answer", though the app was still working on it, and nothing could make it wait longer.
Cause: `AgentSocket.exchange` set a fixed 30-second `SO_RCVTIMEO`, and `readLine` treated the timed-out read like
the end of the stream, so the empty reply read as no answer.
Fix: `AgentCommand.timeout` and `AgentApp.timeout` (30 s by default, 0 for no limit) reach `send` and `exchange`;
`readReply` reports a timed-out read, which throws a `timeout` error naming the wait and warning that the app may
still finish.
Rule: a timeout is a value the caller can set, and running out of it is its own error, never the same as "no answer".

## 2026-12-09 Files saved while the socket started came out owner-only

Symptom: a file another thread of the app created while `AgentSocket.listen` ran got mode 0600 instead of the usual
0644 (the new test sees it within a few hundred starts).
Cause: `listen` set the process umask to 0177 around `bind`; the umask is one value for the whole process, so every
thread creating a file in that moment got it.
Fix: `listen` binds with the umask untouched and `chmod`s the socket to 0600 before `listen(2)`: until then a connect
is refused whatever the mode, and the peer's user id is still checked on every connection.
Rule: never change process-wide state (umask, the current directory, environment variables) to affect one call in a
multithreaded app; set the property on the object itself.

## 2026-12-09 An MCP tool with an underscore in its command never ran

Symptom: a command named with an underscore, like `items mark_done`, showed in `tools/list` as `items_mark_done`, but
calling it answered "unknown tool items mark done"; with `items mark done` also defined, both shared one tool name
and every call ran the second.
Cause: `AgentMCP` made a tool name by turning spaces into `_` and read it back by turning every `_` into a space,
which is not the inverse when a name holds `_`.
Fix: `AgentApp.toolName(for:)` doubles each `_` before turning spaces into `_`, and `command(forTool:)` finds the
command whose tool name matches, so the name is never decoded. Commands without `_` keep their tool names.
Rule: when a name is encoded for another system, look it up by encoding the candidates, never by decoding the input;
and check the encoding keeps different names different.

## 2026-12-09 One number in a request dropped every argument

Symptom: a request on the socket like `{"command":"items add","args":{"title":"Milk","starred":true}}` (a script, or
any client other than AgentKit's own command line) answered "missing --title": the title was there.
Cause: `AgentRouter.handle` read the arguments with `as? [String: String] ?? [:]`; one boolean or number made the
whole cast fail, and the fallback silently gave the command no arguments at all. MCP had its own conversion that
wrote a list as Swift's description of it.
Fix: `AgentArgs.strings(from:)` turns strings, booleans, numbers and null into the command line's strings and
refuses a list or an object with a `usage` error naming it; the router and `AgentMCP.call` both use it.
Rule: never `as? [K: V] ?? [:]` input from outside: one value of another type empties it all. Convert each value and
refuse the one that doesn't fit, by name.

## 2026-12-09 A missing positional value was asked for as an option

Symptom: a command whose id is positional (`benchlog repairs show 3f2a`) answered "missing --id" when the id was left
out, so an agent retried with `--id 3f2a`, which the command line refuses.
Cause: `AgentArgs` held only the values, so `required`, `int` and `bool` couldn't know a name was positional and
always wrote `--name`.
Fix: `AgentArgs.positional` (filled by `AgentRouter.handle` from the command's params) and `AgentArgs.label(_:)`
name a positional param `<id>`; `validate` names it the same way.
Rule: an error message names a value the way the user must type it; when the reader can't know how, pass it the
spelling.

## 2026-12-09 `--starred 0` was read as "starred" and then refused

Symptom: `shelf items add --title Milk --starred 0` failed with "unexpected \"0\"", and `--starred 1` the same way,
though `AgentArgs.bool` reads 1 and 0.
Cause: `parse` took the word after a boolean option as its value only when it was true, false, yes or no; any other
word left the option true and became a positional value.
Fix: `parse` takes the next word when `isBoolean` (the same set `AgentArgs.bool` and `validate` read) accepts it.
Rule: the parser and the reader of a value use one list of what the value may be; never write the list twice.

## 2026-12-09 MCP calls reached the app unchecked

Symptom: an MCP client could call a tool with a required argument missing, an argument the tool doesn't have, `yes`
on a command that isn't destructive, or "lots" for a number, and the app ran the command with it, while the command
line refused the same call with a usage error.
Cause: only the command line's `parse` checked values against the command's params; `AgentMCP.call` converted the
arguments to strings and sent them as they were.
Fix: `AgentApp.validate(_:for:)` holds the one check (unknown names, `yes`, required, whole numbers, booleans);
`parse` ends with it and `call` runs it before `prepare` and before the app.
Rule: every way into the same commands goes through one validation function; a second front door never gets its
own, lighter check.

## 2026-12-09 `--json tasks list` opened the app

Symptom: `thimble --json tasks list` or `benchlog --no-launch status` opened the app's window instead of printing the
result, and the command line never returned.
Cause: `AgentApp.run` treated any first word starting with "-" as a flag from macOS or Xcode
(-NSDocumentRevisionsDebugMode) and returned nil to open the app, before removing its own `--json` and `--no-launch`.
Fix: `run` removes `--json` and `--no-launch` from the whole line first, then looks at the first word; `perform`
takes the launch choice.
Rule: strip the flags you own before deciding a word belongs to someone else.

## 2026-12-09 A socket path too long opened the app and waited 10 seconds

Symptom: with a socket path over 103 bytes the command line opened the app, then failed with "did not answer within
10 seconds" (or "is not running" with --no-launch), never naming the real problem.
Cause: `AgentSocket.send` called `try? exchange(request)`, so the "socket path is too long" error read as "nothing
listens", like every other failure.
Fix: `exchange` throws `app_unavailable` only when connect fails with ENOENT or ECONNREFUSED and `invalid` for anything
else; `send` opens the app and retries only on `app_unavailable` and throws every other error as it is.
Rule: never `try?` an operation whose failure decides what to do next; catch the one error that means "try the other
way" and let the rest through.

## 2026-12-09 The socket thread spun at full CPU and couldn't be stopped

Symptom: when `accept` kept failing (out of file descriptors), the app's socket thread used a whole core, and an app
had no way to stop listening; nothing kept a second `listen()` from starting another thread.
Cause: the accept loop was `while true { guard accept(...) >= 0 else { continue } }` on a detached thread with no
handle kept, so a persistent error looped at once and forever.
Fix: `AgentSocket.Listener` waits in `poll` on the socket and a wake pipe, retries EINTR and ECONNABORTED at once,
backs off from 50 ms up to 2 s on EMFILE, ENFILE, ENOBUFS and ENOMEM, and ends on any other error.
`AgentSocket.stopListening()` and `AgentRouter.stopListening()` end the thread and remove the socket file if it is
still this listener's. A second `listen()` on a path this app listens on returns false and starts nothing.
Rule: every loop around a failing system call needs a back-off for errors that persist and an exit for those that
won't pass; every thread an API starts needs a way to stop it.

## 2026-12-09 A second copy took the socket from the first

Symptom: opening a second copy of the app (or a test copy on the same path) left the first copy unreachable: every
command went to the newest copy, and the first never answered again.
Cause: `AgentSocket.listen` unlinked the socket path before binding, whether or not a live copy was listening on it.
Fix: `listen` first connects to the path; when something answers it returns false and leaves the socket alone. Only a
file nobody answers on, left by a copy that quit, is removed. The listener ignores the empty probe.
Rule: before deleting a Unix socket file to bind it again, connect to it; remove it only when the connect is refused.

## 2026-12-09 A command returning a Date ended the app

Symptom: a command whose result held a `Date`, `URL`, `UUID` or a struct, or a bare string or number printed with
`--json`, ended the process with "terminating due to uncaught exception of type NSException".
Cause: `JSON.data` called `JSONSerialization.data(withJSONObject:)` inside `try?`, but for a value it can't write
JSONSerialization raises an Objective-C exception, which Swift's `try` never catches; a bare top-level string or
number is such a value unless `.fragmentsAllowed` is passed.
Fix: `JSON.isValid` checks first (a bare value wrapped in an array), `JSON.encode` throws an `invalid` error naming the
first bad part, `JSON.data` writes fragments, and `AgentRouter.handle` answers that error instead of crashing.
Rule: never call JSONSerialization's writer on a value you didn't build yourself without `isValidJSONObject` first;
`try?` doesn't protect against Objective-C exceptions.
