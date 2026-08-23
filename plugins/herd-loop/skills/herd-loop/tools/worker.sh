#!/usr/bin/env bash
# worker.sh — append one workers.jsonl record with a RECORDING timestamp from
# the system clock, while preserving the real worker timestamps.
#
# WHY THIS EXISTS: workers.jsonl is the source of truth for whether a loop
# actually offloaded its work, and it was the last telemetry file still written
# by hand. Loops named vendor panes in their task records and wrote no worker
# records at all. A remembered promise is not a control; a tool makes the
# complete record the easy path.
#
# WHY THE FLEET CARES: every task routed to a vendor CLI runs on that vendor own
# quota. Every task a loop keeps for a Claude subagent instead spends the shared
# pool all three loops live on. `vendor` is the discriminator that makes that
# split visible, which is why a record without it is refused.
#
# Usage:
#   <json on stdin> | worker.sh <loop>
#
#   Required: vendor, task.
#   `started_at` / `finished_at` belong to the WORKER and come from its own
#   payload, so they pass through untouched — they are real event data.
#   `recorded_at` is always set from the system clock: it is the one stamp no
#   agent estimates.
#   `token_cost` becomes an explicit null when absent. A null is honest when a
#   vendor does not expose token usage; a guess poisons the ledger, and omission
#   must never be mistaken later for a field still waiting to be filled in.
#
# Example — note the payload comes from a FILE, not an interpolated argument.
# Building it inline in a double-quoted string lets backticks fire command
# substitution and silently delete content from the record:
#   cat > /tmp/worker-rec.json <<'EOF'
#   {"vendor":"codex","task":"impl-auth-42","tier":"implementer","token_cost":null}
#   EOF
#   worker.sh writer < /tmp/worker-rec.json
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
  *) echo "worker.sh: unknown loop '$loop' ($HL_ALL_LOOPS cnc)" >&2; exit 2 ;;
esac

recorded_at="$(date "+%Y-%m-%dT%H:%M:%S%z" | sed 's/\(..\)$/:\1/')"
day="$(date "+%Y-%m-%d")"

[ -n "$HL_ROOT" ] || { echo "worker.sh: no repo resolved; refusing to write" >&2; exit 2; }
repo_dir="$HL_ROOT/$HL_TELEMETRY_DIR/$loop/$day"

# Read the record BEFORE the heredoc — a python heredoc occupies stdin.
payload="$(cat)"

# NO APOSTROPHES BELOW, comments included: quoted heredoc inside a command
# substitution, where bash can mis-parse one as an unterminated quote.
line="$(RECORDED_AT="$recorded_at" LOOP="$loop" PAYLOAD="$payload" python3 <<'PY'
import json, os, sys

try:
    rec = json.loads(os.environ["PAYLOAD"])
except json.JSONDecodeError as exc:
    print("worker.sh: stdin is not valid JSON: %s" % exc, file=sys.stderr)
    sys.exit(2)
if not isinstance(rec, dict):
    print("worker.sh: stdin must be a JSON object", file=sys.stderr)
    sys.exit(2)

loop = os.environ["LOOP"]

# A record copied from another loop would land in the wrong lane of the ledger,
# and no rollup can notice. Fail loudly instead.
if rec.get("loop") not in (None, loop):
    print("worker.sh: record says loop=%r but you passed %r" % (rec.get("loop"), loop), file=sys.stderr)
    sys.exit(2)

missing = [k for k in ("vendor", "task") if not rec.get(k)]
if missing:
    print("worker.sh: record is missing required key(s): %s" % ", ".join(missing), file=sys.stderr)
    sys.exit(2)

rec["recorded_at"] = os.environ["RECORDED_AT"]
rec["loop"] = loop
rec.setdefault("token_cost", None)
print(json.dumps(rec, ensure_ascii=False))
PY
)"

mkdir -p "$repo_dir"
printf '%s\n' "$line" >> "$repo_dir/workers.jsonl"
echo "$line"
