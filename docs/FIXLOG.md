# Fix log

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
