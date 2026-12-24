---
name: verify
description: Verify ping-warden changes with the tests on GitHub's macOS runners. Use before committing, when asked to verify or check a change, or before handoff in ping-warden (menu bar app, protection coordinator, monitor, privileged helper, crash reporting, release tools).
---

# Verify ping-warden

Tests and builds run on GitHub's macOS runners, not on Oliver's Macs. Don't run `swift test`, `xcodebuild test`, `make test` or the check script on a local Mac.

## Steps

1. Commit on a branch, push it and open a pull request. `build.yml` runs the checks on macOS 27 with the newest Xcode GitHub offers:
   ```bash
   gh pr create --repo oliverames/ping-warden --fill
   gh pr checks --repo oliverames/ping-warden --watch
   ```
2. When a check fails, read it with `gh run view <run-id> --repo oliverames/ping-warden --log-failed`, fix it and push again.
3. The workflow runs the package tests and the presentation, helper, monitor, coordinator, crash reporter and release tool suites when native files change. Add a new suite to `build.yml` in the same pull request.
4. Report the run link, its result and the test counts.
