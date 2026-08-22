#!/usr/bin/env bash
# task.sh — append one tasks.jsonl record with a timestamp taken from the SYSTEM
# CLOCK, never from the agent estimate. This is heartbeat.sh lesson applied to
# the file that had the same exposure and no tool.
#
# WHY IT MATTERS HERE SPECIFICALLY:
#   1. rollups and the daily ledger are built on these records, so a drifted ts
#      misattributes work across days — and a record stamped past midnight lands
#      in the WRONG DAY entirely;
#   2. task records are what a fleet audit reads to decide whether a loop is
#      producing, so future stamps make a stalled loop look busy.
#
# Usage:
#   <json on stdin> | task.sh <loop>
#
#   The JSON must be one object with at least: task_id, kind, status.
#   Every other field passes through verbatim.
#
#   Feed it from a FILE or a QUOTED heredoc, never an interpolated shell string:
#   backticks inside a double-quoted argument fire command substitution and
#   silently delete content, leaving valid JSON with a hole in it.
#
# Example:
#   cat > /tmp/rec.json <<'EOF'
#   {"task_id":"pr-42","kind":"bundle","status":"shipped","pr":42,"workers":["codex-1"]}
#   EOF
#   task.sh writer < /tmp/rec.json
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "usage: <json on stdin> | $0 <loop>" >&2
  exit 2
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/config.sh"

loop="$1"
case " $HL_ALL_LOOPS cnc " in
  *" $loop "*) ;;
  *) echo "task.sh: unknown loop '$loop' ($HL_ALL_LOOPS cnc)" >&2; exit 2 ;;
esac

ts="$(date "+%Y-%m-%dT%H:%M:%S%z" | sed 's/\(..\)$/:\1/')"
day="$(date "+%Y-%m-%d")"

[ -n "$HL_ROOT" ] || { echo "task.sh: no repo resolved; refusing to write" >&2; exit 2; }
repo_dir="$HL_ROOT/$HL_TELEMETRY_DIR/$loop/$day"

# Read the record BEFORE the heredoc. A `python3 <<'PY'` heredoc occupies stdin,
# so a script reading sys.stdin there gets its own source text, not the pipe.
payload="$(cat)"

# NO APOSTROPHES BELOW, comments included: quoted heredoc inside a command
# substitution, where bash can mis-parse one as an unterminated quote.
line="$(TS="$ts" LOOP="$loop" PAYLOAD="$payload" WORKERS_FILE="$repo_dir/workers.jsonl" python3 <<'PY'
import json, os, sys

try:
    rec = json.loads(os.environ["PAYLOAD"])
except json.JSONDecodeError as exc:
    print("task.sh: stdin is not valid JSON: %s" % exc, file=sys.stderr)
    sys.exit(2)
if not isinstance(rec, dict):
    print("task.sh: stdin must be a JSON object", file=sys.stderr)
    sys.exit(2)

loop = os.environ["LOOP"]
if rec.get("loop") not in (None, loop):
    print("task.sh: record says loop=%r but you passed %r" % (rec.get("loop"), loop), file=sys.stderr)
    sys.exit(2)

missing = [k for k in ("task_id", "kind", "status") if not rec.get(k)]
if missing:
    print("task.sh: record is missing required key(s): %s" % ", ".join(missing), file=sys.stderr)
    sys.exit(2)

rec["ts"] = os.environ["TS"]
rec["loop"] = loop
rec.setdefault("workers", [])

# A task that NAMES workers the day registry does not have is the shape of a
# loop that delegated and never recorded it. Warn rather than fail: the task
# record is still true and worth keeping, and refusing it would lose real data
# to punish a bookkeeping gap.
named = [w for w in rec.get("workers") or [] if isinstance(w, str)]
if named:
    known = ""
    try:
        with open(os.environ["WORKERS_FILE"]) as fh:
            known = fh.read()
    except Exception:
        known = ""
    unrecorded = [w for w in named if w not in known]
    if unrecorded:
        print(
            "task.sh: WARNING this task names workers with no workers.jsonl entry today: %s "
            "(record each one as you harvest it, with worker.sh)" % ", ".join(unrecorded),
            file=sys.stderr,
        )

print(json.dumps(rec, ensure_ascii=False))
PY
)"

mkdir -p "$repo_dir"
printf '%s\n' "$line" >> "$repo_dir/tasks.jsonl"
echo "$line"
