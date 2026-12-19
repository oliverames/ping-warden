#!/bin/bash
# Fast pre-PR checks for ping-warden. Runs on macOS and on Linux cloud sessions from a fresh clone.
# Mirrors the local parts of .github/workflows/build.yml; Xcode builds and release signing are not included.
set -uo pipefail
cd "$(dirname "$0")/.."

FAILED=()
run() { local name="$1"; shift; echo "== $name"; "$@" || FAILED+=("$name"); }
wait_py() { local name="$1" pid="$2" log="$3"; echo "== $name"; wait "$pid" || { tail -n 40 "$log"; FAILED+=("$name"); }; }
skip() { echo "== $1: skipped ($2)"; }

if command -v swift >/dev/null 2>&1; then
  run "swift test (core package)" swift test
else
  skip "swift test" "swift not installed"
fi

# The monitor and coordinator suites are the slowest (about a minute each), so run them side by side.
PYLOG="$(mktemp -d)"
python3 scripts/test_monitor.py > "$PYLOG/monitor" 2>&1 & MON=$!
python3 scripts/test_coordinator.py > "$PYLOG/coordinator" 2>&1 & COO=$!
run "python: test_release_tools" python3 scripts/test_release_tools.py

if command -v xcrun >/dev/null 2>&1; then
  run "helper tests (clang, sanitizers)" bash scripts/test_helper.sh
  run "crash reporter tests" bash scripts/test_crash_reporter.sh
else
  skip "helper and crash reporter tests" "need xcrun, skipped on Linux"
fi

wait_py "python: test_monitor" "$MON" "$PYLOG/monitor"
wait_py "python: test_coordinator" "$COO" "$PYLOG/coordinator"
rm -rf "$PYLOG"

SHELL_SCRIPTS=(
  PingWarden/PingWarden/notarize.sh PingWarden/PingWarden/release.sh PingWarden/create-dmg.sh
  scripts/render_release_notes.sh scripts/release_validation.sh scripts/run-smoke-tests.sh
  scripts/test_helper.sh scripts/test_crash_reporter.sh scripts/check.sh
)
for f in "${SHELL_SCRIPTS[@]}"; do run "bash -n $f" bash -n "$f"; done
if command -v shellcheck >/dev/null 2>&1; then
  run "shellcheck (errors)" shellcheck --severity=error "${SHELL_SCRIPTS[@]}"
else
  skip "shellcheck" "not installed"
fi

run "appcast XML parses" python3 -c 'import sys,xml.dom.minidom as m; [m.parse(f) for f in sys.argv[1:]]' appcast.xml appcast-beta.xml

if [ ${#FAILED[@]} -gt 0 ]; then
  printf 'Failed checks:\n'; printf '  - %s\n' "${FAILED[@]}"; exit 1
fi
echo "All checks passed"
