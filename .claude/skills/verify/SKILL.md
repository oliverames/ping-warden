---
name: verify
description: Run targeted local verification for ping-warden changes before committing.
---

# Verify ping-warden

Run targeted checks for what changed before committing or handing off.

## Steps

1. Run the project checks:
   ```bash
   swift build
swift test
   ```
2. If presentation logic changed, run `swift scripts/PresentationTests.swift` as well.
3. Report the exact commands run, exit codes, and observed output.
