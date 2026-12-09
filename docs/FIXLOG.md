# Fix log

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
