#!/usr/bin/env bash
# vendors.sh — the one-line switch for WHICH vendors the fleet may use.
#
# The fleet is vendor-first by charter: loops route work to the vendor CLIs and
# fall back to a Claude subagent only when a vendor is unavailable. Loops are
# meter-blind — they read vendor-availability.json and obey whatever `ok` says.
# This is the human-facing way to set that, without anyone having to remember
# quarantine syntax or TTLs.
#
#   vendors.sh                    show the current policy (who is allowed, why)
#   vendors.sh all                allow every configured vendor
#   vendors.sh claude-only        allow none — every task runs on a Claude subagent
#   vendors.sh codex grok         allow exactly these; everything else is blocked
#   vendors.sh only codex         same thing; 'only' is optional sugar
#
# Options:
#   --ttl-min N   how long the block lasts (default 2880 = 48h)
#   --reason TXT  recorded on each blocked vendor and shown in `vendors.sh`
#
# A block is a QUARANTINE WITH AN EXPIRY, never a permanent edit. A forgotten
# policy then heals itself instead of silently starving the fleet of vendors
# forever — which reads, from the outside, as the fleet mysteriously getting
# slower and more expensive for weeks.
#
# NB: this sets POLICY (what you allow). The usage meters still apply on top — a
# vendor you allow can still be TAPPED by its own quota gate, and that is a
# separate, automatic stop.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/config.sh"

QUAR="${VENDOR_QUARANTINE_FILE:-$HL_CACHE/vendor-quarantine.json}"
TTL_MIN=2880
REASON=""

die() { echo "vendors.sh: $*" >&2; exit 1; }

args=""
while (( $# )); do
  case "$1" in
    --ttl-min) TTL_MIN="${2:?--ttl-min needs a value}"; shift 2 ;;
    --reason)  REASON="${2:?--reason needs a value}"; shift 2 ;;
    only)      shift ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *)         args="${args:+$args }$1"; shift ;;
  esac
done

show() {
  echo "configured vendors: ${HL_VENDORS:-（none）}"
  echo
  python3 - "$QUAR" <<'PY'
import json, os, sys, time
p = sys.argv[1]
try:
    d = json.load(open(p))
except Exception:
    d = {}
now = time.time()
live = {k: v for k, v in d.items() if float(v.get("until", 0)) > now}
if not live:
    print("policy: ALL configured vendors allowed (no quarantine in force)")
else:
    print("policy: quarantined —")
    for k, v in sorted(live.items()):
        mins = int((float(v["until"]) - now) / 60)
        print("  %-10s %s (%dm left)" % (k, v.get("reason") or "no reason given", mins))
PY
  echo
  echo "live availability (policy AND meters):"
  bash "$HERE/usage.sh" vendor-priority 2>/dev/null || echo "  (no meter data — run: usage.sh vendor-scrape --force)"
}

if [[ -z "$args" ]]; then show; exit 0; fi

allowed=""
case "$args" in
  all)         allowed="$HL_VENDORS" ;;
  claude-only) allowed="" ;;
  *)           allowed="$args" ;;
esac

# Validate before writing: a typo would quarantine every real vendor and leave
# the fleet running everything on the shared Claude budget, quietly.
for v in $allowed; do
  case " $HL_VENDORS " in
    *" $v "*) ;;
    *) die "'$v' is not a configured vendor (configured: ${HL_VENDORS:-none})" ;;
  esac
done

blocked=""
for v in $HL_VENDORS; do
  case " $allowed " in
    *" $v "*) ;;
    *) blocked="${blocked:+$blocked }$v" ;;
  esac
done

mkdir -p "$(dirname "$QUAR")"
BLOCKED="$blocked" TTL_MIN="$TTL_MIN" REASON="$REASON" QUAR="$QUAR" python3 <<'PY'
import json, os, time

quar = os.environ["QUAR"]
blocked = os.environ["BLOCKED"].split()
ttl = float(os.environ["TTL_MIN"]) * 60
reason = os.environ["REASON"] or "operator policy"
now = time.time()

# Recompute from scratch every time. Merging with the previous set is how a
# vendor you meant to re-enable stays blocked because an older entry outlived
# the new policy.
out = {v: {"until": now + ttl, "reason": reason, "set_at": now} for v in blocked}
with open(quar, "w") as fh:
    json.dump(out, fh, indent=2)
    fh.write("\n")
print("blocked: " + (", ".join(blocked) if blocked else "(none)"))
print("expires in %d minutes" % (ttl / 60))
PY

# Rewrite the file loops actually read, so the policy takes effect on the next
# dispatch instead of at the next governor tick.
bash "$HERE/usage.sh" vendor-availability >/dev/null 2>&1 || true
echo
show
