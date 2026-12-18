# Review instructions

Failure in this repo means broken menu bar / network monitoring logic, broken Control Center integration, or SwiftPM build/test regressions. Those are always Important.

- Every claim about behavior needs a file path and line number as evidence.
- If a bug is part of a pattern, name the pattern so every call site gets fixed.
- Verify network probe error handling and offline/timeout states do not hang the main thread.
- Skip lockfiles and anything `swift test` already checks.
- Style and naming are a Nit. Report five of those at most.
