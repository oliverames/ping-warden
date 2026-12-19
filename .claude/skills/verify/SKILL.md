---
name: verify
description: Run targeted local verification for ping-warden changes. Use before committing, when asked to verify or check a change, or before handoff in ping-warden (menu bar app, protection coordinator, monitor, privileged helper, crash reporting, release tools).
---

# Verify ping-warden

Run only the checks that cover what changed, then report them. Wrap compile-heavy commands in `apple-development:apple-dev`'s `build-slots/scripts/slot-run.sh` (`"$SLOT" ping-warden <command>`).

Run `bash scripts/check.sh` as the pre-PR gate; it runs every fast check and lists failures.

## Steps

1. For changes to `PingWarden/PingWarden/Core`, run the package tests:
   ```bash
   swift build
   swift test
   ```
2. Add the script that covers the changed area. Each compiles production sources against inert fixtures, so none touches the live helper, radios, or real preferences.

   | Changed area | Command |
   |---|---|
   | Presentation (menus, alerts, status text) | `python3 scripts/test_presentation.py --repo .` |
   | Protection coordinator | `python3 scripts/test_coordinator.py` |
   | Monitor | `python3 scripts/test_monitor.py` |
   | Privileged helper | `bash scripts/test_helper.sh` |
   | Crash reporting | `bash scripts/test_crash_reporter.sh` |
   | Release, appcast, or Gumroad tools | `python3 scripts/test_release_tools.py` |

3. Report the exact commands, exit codes, and observed output.
