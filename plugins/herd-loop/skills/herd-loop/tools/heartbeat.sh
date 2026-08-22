#!/usr/bin/env bash
# heartbeat.sh — append one loop heartbeat with a timestamp taken from the
# SYSTEM CLOCK, never from the agent estimate.
#
# WHY THIS EXISTS: loops hand-wrote `ts` fields by estimating the time, and the
# estimates ran FAST — up to an hour ahead. A future stamp is not cosmetic:
#   1. it makes a wedged loop look permanently fresh, so the staleness audit in
#      `launch.sh reap` can never fire — the watchdog goes blind exactly when it
#      matters;
#   2. it corrupts every rollup and ledger built on these records.
# A promise to be careful regressed repeatedly. A tool cannot estimate, so this
# is the fix — there is deliberately no flag to override the clock.
#
# It also writes BOTH files every time: the cache copy (which the launcher reads
# for liveness) and the in-repo telemetry copy (which survives as history).
# Writing only one is its own recurring bug.
#
# Usage:
#   heartbeat.sh <loop> <action> <outcome> [k=v ...]
#
#   k=v pairs merge into the record. Known keys are typed:
#     subagents=N panes=N   -> workers:{subagents,panes}
#     ctx_k=N  next_wake_s=N  cost_note=<str>  pr=<str>
#   Anything else is added as a string field — deliberately open, so a loop can
#   attach an ad-hoc note without a code change.
#
#   A DOTTED key is never a valid ad-hoc field: it is a loop reaching for the
#   nested PATH inside the record. `workers.subagents=0` used to be accepted
#   literally, producing a record with BOTH a correct nested `workers` object
#   and stray flat "workers.subagents" keys. It looks fine at a glance and
#   parses as JSON, which is exactly the shape drift that makes a rollup
#   undercount. So the two real paths are accepted as aliases and every other
#   dotted key is a hard error.
#
# Example:
#   heartbeat.sh ship merge+triage "merged #17" panes=0 subagents=0 ctx_k=150
set -euo pipefail

if [ $# -lt 3 ]; then
  echo "usage: $0 <loop> <action> <outcome> [k=v ...]" >&2
  exit 2
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/config.sh"

loop="$1"; action="$2"; outcome="$3"; shift 3

# <loop> becomes a path segment under the cache and the telemetry dir. An
# arbitrary value would write outside the ledger.
case " $HL_ALL_LOOPS cnc " in
  *" $loop "*) ;;
  *) echo "heartbeat.sh: unknown loop '$loop' ($HL_ALL_LOOPS cnc)" >&2; exit 2 ;;
esac

# The whole point: the clock comes from the system, not from an argument.
ts="$(date "+%Y-%m-%dT%H:%M:%S%z" | sed 's/\(..\)$/:\1/')"
day="$(date "+%Y-%m-%d")"          # LOCAL date — the ledger is kept in local days

cache_dir="$HL_CACHE/$loop"
mkdir -p "$cache_dir"

repo_dir=""
if [ -n "$HL_ROOT" ]; then
  repo_dir="$HL_ROOT/$HL_TELEMETRY_DIR/$loop/$day"
  mkdir -p "$repo_dir" 2>/dev/null || repo_dir=""
fi

line="$(TS="$ts" ACTION="$action" OUTCOME="$outcome" python3 - "$@" <<'PY'
import json, os, sys

rec = {
    "ts": os.environ["TS"],
    "action": os.environ["ACTION"],
    "outcome": os.environ["OUTCOME"],
    "workers": {"subagents": 0, "panes": 0},
}

ints = {"subagents", "panes", "ctx_k", "next_wake_s"}
for pair in sys.argv[1:]:
    if "=" not in pair:
        print("heartbeat.sh: ignoring malformed pair %r" % pair, file=sys.stderr)
        continue
    k, v = pair.split("=", 1)
    # No apostrophes in this block: it is a quoted heredoc nested in a command
    # substitution, where bash can mis-parse one as an unterminated quote.
    if k in ("workers.subagents", "workers.panes"):
        k = k.split(".", 1)[1]
    elif "." in k:
        print(
            "heartbeat.sh: dotted key %r is not a field; use subagents=/panes=/"
            "ctx_k=/next_wake_s=/cost_note= or a plain name" % k,
            file=sys.stderr,
        )
        sys.exit(2)
    if k in ints:
        try:
            v = int(v)
        except ValueError:
            print("heartbeat.sh: %s must be an integer, got %r" % (k, v), file=sys.stderr)
            sys.exit(2)
    if k in ("subagents", "panes"):
        rec["workers"][k] = v
    else:
        rec[k] = v

print(json.dumps(rec, ensure_ascii=False))
PY
)"

printf '%s\n' "$line" >> "$cache_dir/$day.jsonl"
if [ -n "$repo_dir" ]; then
  cp "$cache_dir/$day.jsonl" "$repo_dir/heartbeats.jsonl"
else
  echo "heartbeat.sh: no telemetry dir resolved; wrote the cache copy only" >&2
fi

echo "$line"
