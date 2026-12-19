#!/bin/bash
# Cloud-gated Stop hook for ping-warden.
# Runs scripts/check.sh only in cloud sessions (CLAUDE_CODE_REMOTE=true) so local hooks stay fast.
[ "$CLAUDE_CODE_REMOTE" = "true" ] || exit 0
cd "$CLAUDE_PROJECT_DIR" || exit 2

# Key the retry counter and log by session so concurrent sessions do not share state.
SID="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("session_id") or "")' 2>/dev/null)"
SID="$(printf '%s' "${SID:-$PPID}" | tr -cd 'A-Za-z0-9_-')"
STATE="${TMPDIR:-/tmp}/ping-warden-check.${SID:-$PPID}"
TRIES="$STATE.tries"
LOG="$STATE.log"

# Test everything the branch changed, not only uncommitted work.
BASE="$(git merge-base HEAD origin/main 2>/dev/null || echo HEAD)"

if CHECK_BASE="$BASE" bash scripts/check.sh > "$LOG" 2>&1 < /dev/null; then
  rm -f "$TRIES" "$LOG"
  echo "Checks passed"
  exit 0
fi

echo try >> "$TRIES"
if [ "$(wc -l < "$TRIES")" -gt 3 ]; then
  rm -f "$TRIES"
  echo '{"systemMessage": "scripts/check.sh is still failing after three tries"}'
  exit 0
fi

echo "scripts/check.sh failed:" >&2
tail -n 80 "$LOG" | tail -c 8000 >&2
echo "If a check is wrong or you cannot reach something, stop and say what is blocking you." >&2
echo "Checks failed"
exit 2
