#!/usr/bin/env bash
# usage.sh — the cost governor. THE CNC IS THE ONLY COST-AWARE AGENT.
#
# Loops stay meter-blind on purpose: a loop that reads its own budget starts
# rationing its own work, badly and invisibly. Instead the CNC reads the meters
# and PACES the loops — it winds them down and brings them back.
#
# Sources:
#   claude  — the Claude Code statusline payload, tee'd to a cache file by the
#             wrapper `install-exporter` writes. That payload carries Anthropic
#             own rate_limits (five_hour / seven_day used_percentage + resets_at),
#             so this is the real budget, not an estimate. Any live Claude
#             session refreshes it every ~10s.
#   vendors — a scrape of each vendor CLI quota screen in a throwaway herdr pane
#             (vendor-scrape.sh), cached with a TTL because it costs a pane.
#   ci      — GitHub Actions minutes, from the billing API when the token has the
#             scope, else estimated from run wall-clock.
#
# INVARIANT: every report MUST account for the CNC own burn. The meters are
# ACCOUNT-WIDE — fleet plus CNC plus whatever the human is doing in another
# window — so a report that quietly attributes all of it to the loops is wrong
# in the direction that gets the fleet blamed for the operator own usage.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/config.sh"

mkdir -p "$(dirname "$HL_LEDGER")" "$HL_SESSIONS_DIR" 2>/dev/null || true

VENDOR_USAGE_FILE="${VENDOR_USAGE_FILE:-$HL_CACHE/vendor-usage.json}"
VENDOR_AVAIL_FILE="${VENDOR_AVAIL_FILE:-$HL_CACHE/vendor-availability.json}"
VENDOR_QUARANTINE_FILE="${VENDOR_QUARANTINE_FILE:-$HL_CACHE/vendor-quarantine.json}"
CI_USAGE_FILE="${CI_USAGE_FILE:-$HL_CACHE/ci-usage.json}"
CI_AVAIL_FILE="${CI_AVAIL_FILE:-$HL_CACHE/ci-availability.json}"

SUBS="claude $HL_VENDORS"

# ------------------------------------------------------------------ claude meter
read_meter() { # -> "five_pct seven_pct five_reset seven_reset age_s state"
  # The shared meter file is a single slot that EVERY live Claude session
  # overwrites with ITS OWN payload — and a session payload freezes at whatever
  # it saw on its last API call. So the exporter also writes one file per
  # session, and this reads all of them.
  #
  # mtime does NOT establish freshness: an idle session keeps re-rendering a
  # frozen payload, so the file looks new while the numbers are hours old. A
  # payload is LIVE iff its five_hour window has not already reset
  # (five_hour.resets_at > now) — a 5h window is at most 5h ahead, so a reset in
  # the past PROVES the snapshot is stale.
  #
  # Each meter is chosen independently by its maximum used percentage, so a cool
  # weekly reading cannot mask a hotter one just because it won the 5h pick.
  python3 - "$HL_METER" "$HL_SESSIONS_DIR" <<'EOF'
import glob, json, math, os, sys, time
p, sessions = sys.argv[1:3]
five_best, week_best, deadline = None, None, time.time() + 3.0
freshest_age = None
while time.time() < deadline:
    paths = [p] + glob.glob(os.path.join(sessions, "*.json"))
    for path in paths:
        try:
            age = max(0, int(time.time() - os.stat(path).st_mtime))
            if path != p and age > 24 * 60 * 60:
                continue
            with open(path) as source:
                d = json.load(source)
            rl = d.get("rate_limits") or {}
            fh, sd = rl.get("five_hour") or {}, rl.get("seven_day") or {}
            fr = float(fh.get("resets_at"))
            f = float(fh.get("used_percentage"))
            if not all(math.isfinite(v) for v in (fr, f)):
                continue
            freshest_age = age if freshest_age is None else min(freshest_age, age)
            try:
                sr = float(sd.get("resets_at"))
                s = float(sd.get("used_percentage"))
                if not all(math.isfinite(v) for v in (sr, s)):
                    raise ValueError("invalid weekly meter")
            except Exception:
                s, sr = None, 0
        except Exception:
            continue
        if fr > time.time():                    # live window -> snapshot is current
            candidate = (f, fr, age)
            if five_best is None or candidate[:2] > five_best[:2]:
                five_best = candidate
            if s is not None:
                candidate = (s, sr, age)
                if week_best is None or candidate[:2] > week_best[:2]:
                    week_best = candidate
    if five_best is not None:
        break
    time.sleep(0.2)
if five_best is None:
    # Every candidate was missing, frozen or unparsable. Say so explicitly —
    # an unreadable meter must never be reported as a low one.
    print(-1, -1, 0, 0, freshest_age if freshest_age is not None else -1, "unreadable")
    sys.exit(0)
f, fr, five_age = five_best
if week_best is None:
    print(round(f), -1, int(fr), 0, five_age, "weekly-unreadable")
    sys.exit(0)
s, sr, week_age = week_best
print(round(f), round(s), int(fr), int(sr), max(five_age, week_age), "ok")
EOF
}

cmd_claude() {
  set -- $(read_meter)
  python3 - "$@" <<'EOF'
import sys, time
f, s, fr, sr, age = map(int, sys.argv[1:6])
state = sys.argv[6] if len(sys.argv) > 6 else "unreadable"
def when(ts): return time.strftime("%a %H:%M", time.localtime(ts)) if ts else "?"
age_label = "%ds" % age if age >= 0 else "unavailable"
if state == "unreadable":
    print("claude: no valid payload (all frozen / unparsable) | meter age " + age_label)
    print("warning: Claude meter unreadable — check the statusline exporter and keep a live Claude session", file=sys.stderr)
elif state == "weekly-unreadable":
    print("claude: session(5h) %d%% (resets %s) | weekly unreadable | meter age %s" % (f, when(fr), age_label))
    print("warning: Claude weekly meter unreadable", file=sys.stderr)
else:
    print("claude: session(5h) %d%% (resets %s) | weekly %d%% (resets %s) | meter age %s"
          % (f, when(fr), s, when(sr), age_label))
if state != "unreadable" and age > 300:
    print("warning: meter stale >5min — is any Claude session rendering a statusline?", file=sys.stderr)
EOF
}

# ------------------------------------------------------------------ vendor meters
read_vendor() { # <name> -> "<used_pct> <source>"; -1 means unreadable
  python3 - "$VENDOR_USAGE_FILE" "$1" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    v = d.get(sys.argv[2]) or {}
    pct = v.get("weekly_used_pct")
    if pct is None:
        print(-1, "unreadable")
    else:
        print(int(round(float(pct))), v.get("source") or "scrape")
except Exception:
    print(-1, "no-cache")
PY
}

read_vendor_5h() { # <name> -> "<used_pct>"; -1 when the CLI exposes no 5h figure
  python3 - "$VENDOR_USAGE_FILE" "$1" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    v = d.get(sys.argv[2]) or {}
    pct = v.get("five_h_used_pct")
    print(-1 if pct is None else int(round(float(pct))))
except Exception:
    print(-1)
PY
}

read_sub() { # <name> -> "<pct> <source>"
  if [[ "$1" == "claude" ]]; then
    set -- $(read_meter); echo "${2:--1} statusline"      # weekly used_percentage
  else
    read_vendor "$1"
  fi
}

cmd_vendors() {
  local name
  if [[ -z "$HL_VENDORS" ]]; then
    echo "no vendors configured — every delegation falls back to a Claude subagent on the shared budget"
    return 0
  fi
  echo "vendor meters (from $VENDOR_USAGE_FILE):"
  for name in $HL_VENDORS; do
    set -- $(read_vendor "$name")
    echo "  $name: weekly ${1:-?}% used (${2:-?}) | 5h $(read_vendor_5h "$name")%"
  done
}

cmd_vendor_scrape() { bash "$HERE/vendor-scrape.sh" "${1:---force}"; }

# A vendor is TAPPED at the same 25/75 rule the fleet uses on itself: weekly
# >= 75% OR 5h >= 25%. A tapped vendor does NOT wind the fleet down — loops just
# stop routing to it and fall back to another vendor, or to a Claude subagent.
vendor_tapped() { # <name> -> 0 tapped, 1 usable, 2 unknown
  local name="$1" week h5
  set -- $(read_vendor "$name"); week="${1:--1}"
  h5="$(read_vendor_5h "$name")"
  if [[ "$week" == "-1" && "$h5" == "-1" ]]; then return 2; fi
  if [[ "$week" != "-1" ]] && (( week >= HL_VENDOR_TAP_WEEKLY_PCT )); then return 0; fi
  if [[ "$h5"   != "-1" ]] && (( h5   >= HL_VENDOR_TAP_5H_PCT )); then return 0; fi
  return 1
}

vendor_quarantined() { # <name> -> 0 if quarantined and not expired
  python3 - "$VENDOR_QUARANTINE_FILE" "$1" <<'PY'
import json, sys, time
try:
    d = json.load(open(sys.argv[1]))
    e = (d.get(sys.argv[2]) or {})
    # A quarantine ALWAYS expires. A permanent block is a policy nobody
    # remembers setting, and it starves the fleet of vendors forever.
    sys.exit(0 if e and float(e.get("until", 0)) > time.time() else 1)
except Exception:
    sys.exit(1)
PY
}

cmd_vendor_ok() { # exit 0 = use it, 1 = do not
  local name="${1:?usage: usage.sh vendor-ok <vendor>}"
  if vendor_quarantined "$name"; then echo "$name: QUARANTINED (policy)"; return 1; fi
  vendor_tapped "$name"; local rc=$?
  case $rc in
    0) echo "$name: TAPPED (weekly >= ${HL_VENDOR_TAP_WEEKLY_PCT}% or 5h >= ${HL_VENDOR_TAP_5H_PCT}%)"; return 1 ;;
    # Unknown utilization -> USE. An absent meter is not evidence of overspend,
    # and refusing a vendor on a missing reading pushes the work onto the shared
    # Claude pool, which is the budget that actually matters.
    2) echo "$name: unknown utilization — USE (an unreadable meter is not evidence of overspend)"; return 0 ;;
    *) echo "$name: ok"; return 0 ;;
  esac
}

cmd_vendor_availability() { # write the file loops read for routing
  [[ "${VENDOR_SKIP_SCRAPE:-0}" == "1" ]] || bash "$HERE/vendor-scrape.sh" >/dev/null 2>&1 || true
  local name state reason out="" first=1
  for name in $HL_VENDORS; do
    if vendor_quarantined "$name"; then state=false; reason=quarantined
    else
      vendor_tapped "$name"
      case $? in
        0) state=false; reason=tapped ;;
        2) state=true;  reason=unknown-meter ;;
        *) state=true;  reason=ok ;;
      esac
    fi
    (( first )) || out="$out,"
    first=0
    out="$out\"$name\":{\"ok\":$state,\"reason\":\"$reason\"}"
  done
  mkdir -p "$(dirname "$VENDOR_AVAIL_FILE")"
  printf '{"ts":"%s","vendors":{%s}}\n' "$(date -u +%FT%TZ)" "$out" > "$VENDOR_AVAIL_FILE"
  cat "$VENDOR_AVAIL_FILE"
}

cmd_vendor_priority() { # rank usable vendors by weekly headroom
  local name week best_line="" tapped="" quar=""
  for name in $HL_VENDORS; do
    if vendor_quarantined "$name"; then quar="${quar:+$quar }$name"; continue; fi
    set -- $(read_vendor "$name"); week="${1:--1}"
    if vendor_tapped "$name"; then tapped="${tapped:+$tapped }$name"; continue; fi
    [[ "$week" == "-1" ]] && week=0
    best_line="$best_line$(( 100 - week )) $name"$'\n'
  done
  echo "PRIORITY: $(printf '%s' "$best_line" | sort -rn | awk '{printf "%s(%s%% headroom) ", $2, $1}')"
  [[ -n "$tapped" ]] && echo "TAPPED: $tapped (do not route here until it frees)"
  [[ -n "$quar"   ]] && echo "QUARANTINED: $quar (policy — never in PRIORITY)"
  return 0
}

# ------------------------------------------------------------------ CI minutes
ci_scrape() {
  local age
  if [[ -f "$CI_USAGE_FILE" && "${1:-}" != "--force" ]]; then
    age="$(python3 -c "
import json,sys,time
try:
    print(int((time.time()-json.load(open('$CI_USAGE_FILE')).get('epoch',0))/60))
except Exception: print(99999)" 2>/dev/null || echo 99999)"
    (( age < 45 )) && return 0
  fi
  [[ "${CI_SKIP_SCRAPE:-0}" == "1" ]] && return 0
  command -v gh >/dev/null || return 0
  INCLUDED="$HL_CI_INCLUDED_MINUTES" OUT="$CI_USAGE_FILE" python3 <<'PY'
import json, os, subprocess, time

included = int(os.environ["INCLUDED"])
out = {"epoch": int(time.time()), "source": "unknown", "used_min": None,
       "included_min": included}

def gh(args):
    try:
        r = subprocess.run(["gh"] + args, capture_output=True, text=True, timeout=30)
        return r.stdout if r.returncode == 0 else ""
    except Exception:
        return ""

login = (gh(["api", "user", "--jq", ".login"]) or "").strip()
# The canonical billing API needs the `user` OAuth scope. When it is there,
# trust it — it is the same number GitHub bills on.
if login:
    raw = gh(["api", "/users/%s/settings/billing/actions" % login])
    try:
        d = json.loads(raw)
        out["used_min"] = int(d.get("total_minutes_used", 0))
        out["included_min"] = int(d.get("included_minutes", included) or included)
        out["source"] = "billing"
    except Exception:
        pass

# Fallback: sum this cycle run wall-clock. Approximate on purpose — an estimate
# that gates at the right order of magnitude beats no gate at all.
if out["used_min"] is None:
    raw = gh(["run", "list", "--limit", "100", "--json", "startedAt,updatedAt,conclusion"])
    try:
        runs = json.loads(raw or "[]")
        import datetime as dt
        now = dt.datetime.now(dt.timezone.utc)
        cycle_start = now.replace(day=1, hour=0, minute=0, second=0, microsecond=0)
        total = 0.0
        for r in runs:
            try:
                s = dt.datetime.fromisoformat(r["startedAt"].replace("Z", "+00:00"))
                e = dt.datetime.fromisoformat(r["updatedAt"].replace("Z", "+00:00"))
            except Exception:
                continue
            if s < cycle_start:
                continue
            total += max(0.0, (e - s).total_seconds() / 60.0)
        if runs:
            out["used_min"] = int(total)
            out["source"] = "estimate"
    except Exception:
        pass

with open(os.environ["OUT"], "w") as fh:
    json.dump(out, fh, indent=2)
PY
}

read_ci_usage() { # -> "<used_pct> <remaining_min> <used_min> <included_min> <source>"
  python3 - "$CI_USAGE_FILE" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    used, inc = d.get("used_min"), d.get("included_min") or 0
    if used is None or not inc:
        print(-1, -1, -1, inc or -1, "unknown")
    else:
        print(int(round(100.0 * used / inc)), max(0, inc - used), used, inc, d.get("source") or "unknown")
except Exception:
    print(-1, -1, -1, -1, "unknown")
PY
}

cmd_ci_minutes() { ci_scrape "${1:-}"; set -- $(read_ci_usage); echo "ci-minutes: ${3} / ${4} used (${1}% used, ${2} min left) [${5}]"; }

cmd_ci_ok() {
  ci_scrape; set -- $(read_ci_usage)
  local pct="${1:--1}"
  # Unknown -> do not gate. Refusing to run CI on a missing reading stops the
  # fleet from shipping for a bookkeeping problem.
  [[ "$pct" == "-1" ]] && { echo "ci: unknown — not gating"; return 0; }
  if (( pct >= HL_CI_USED_MAX_PCT )); then echo "ci: THROTTLE (${pct}% >= ${HL_CI_USED_MAX_PCT}%)"; return 1; fi
  echo "ci: ok (${pct}%)"; return 0
}

cmd_ci_availability() {
  ci_scrape; set -- $(read_ci_usage)
  local pct="${1:--1}" throttle=false
  [[ "$pct" != "-1" ]] && (( pct >= HL_CI_USED_MAX_PCT )) && throttle=true
  mkdir -p "$(dirname "$CI_AVAIL_FILE")"
  printf '{"ts":"%s","used_pct":%s,"throttle":%s}\n' "$(date -u +%FT%TZ)" "$pct" "$throttle" > "$CI_AVAIL_FILE"
  cat "$CI_AVAIL_FILE"
}

# ------------------------------------------------------------------ snapshot
cmd_snapshot() { # snapshot <label>
  local label="${1:?usage: usage.sh snapshot <label>}" out="" name pct src
  for name in $SUBS; do
    set -- $(read_sub "$name"); pct="${1:--1}"; src="${2:-unavailable}"
    out="$out,\"$name\":$pct,\"${name}_src\":\"$src\""
  done
  printf '{"ts":"%s","label":"%s"%s}\n' "$(date -u +%FT%TZ)" "$label" "$out" >> "$HL_LEDGER"
  echo "snapshot '$label':$out"
}

# ------------------------------------------------------------------ raise
# EVERY METER THE GOVERNOR CANNOT READ RAISES. Two questions, two answers: an
# unreadable meter NEVER gates (an absent meter is not evidence of overspend),
# but the human is ALWAYS told. Without this, a key disappears, the governor
# prints "unknown", the fleet spends unmetered, and nobody finds out.
UNMETERED_COUNT=0
UNMETERED_CHIPS=""
unmetered_raise() { # <signal> <cause> <header> <body> [<option>...]
  local signal="$1" cause="$2" header="$3" body="$4"; shift 4
  UNMETERED_COUNT=$((UNMETERED_COUNT+1))
  UNMETERED_CHIPS="${UNMETERED_CHIPS:+$UNMETERED_CHIPS, }$signal($cause)"
  [[ "${GOVERNOR_RAISE:-1}" == "1" ]] || return 0
  local args=(enqueue --from governor --header "$header" --question "$body")
  local o
  for o in "$@"; do args+=(--option "$o"); done
  bash "$HERE/ask.sh" "${args[@]}" >/dev/null 2>&1 || true
}

# A meter that recovers releases its dedupe key, so a LATER break is heard again
# instead of being silently swallowed by the first one.
unmetered_clear() { # <signal>
  python3 - "$HL_PAGED_FILE" "$1" <<'PY'
import json, sys
path, signal = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(path))
except Exception:
    sys.exit(0)
changed = False
for k in [k for k in d if k.startswith("ask_governor_") and signal in json.dumps(d[k])]:
    del d[k]; changed = True
if changed:
    json.dump(d, open(path, "w"), indent=2)
PY
}

# ------------------------------------------------------------------ governor
cmd_governor() {
  local base_line name pct src base base_src used out="" verdict="OK"
  local five week five_reset meter_unknown=0 weekly_abs_halt=0 ci_halt=0
  local claude_broken="" vendors_broken="" caps_unenforced=""

  base_line="$(grep '"label": *"fleet-up"' "$HL_LEDGER" 2>/dev/null | tail -1 || true)"
  set -- $(read_meter)
  five="${1:--1}"; five="${five%%.*}"
  week="${2:--1}"; week="${week%%.*}"
  five_reset="${3:-0}"

  echo "governor: weekly envelope=+${HL_WEEKLY_ENVELOPE_PTS}pts/subscription | 5h pacing gate=${HL_FIVEH_PAUSE_PCT}% | 5h now=${five}%"
  echo "  (meters are ACCOUNT-WIDE: fleet + CNC + your own sessions combined — every report must state the CNC own share)"

  # 5-hour PACING gate. Raw 5h %, because that window self-resets: this is a
  # pause, never an escalation, and it re-ups on its own at the reset.
  if [[ "$five" == "-1" ]]; then
    meter_unknown=1; claude_broken="5h"
    echo "  claude 5h: unreadable — check the exporter and keep a live Claude session; holding posture"
  elif (( five >= HL_FIVEH_PAUSE_PCT )); then
    verdict="PAUSE"
  fi

  for name in $SUBS; do
    set -- $(read_sub "$name"); pct="${1:--1}"; pct="${pct%%.*}"; src="${2:-?}"
    out="$out,\"$name\":$pct"
    base="$(printf '%s' "$base_line" | NAME="$name" python3 -c "
import sys,json,os
print((json.loads(sys.stdin.read() or '{}')).get(os.environ['NAME'], -1))" 2>/dev/null || echo -1)"
    base="${base%%.*}"
    base_src="$(printf '%s' "$base_line" | NAME="$name" python3 -c "
import sys,json,os
print((json.loads(sys.stdin.read() or '{}')).get(os.environ['NAME'] + '_src', ''))" 2>/dev/null || true)"

    if [[ "$pct" == "-1" ]]; then
      vendors_broken="${vendors_broken:+$vendors_broken,}$name"
      echo "  $name: unreadable ($src) — cap UNENFORCED"; continue
    fi
    if [[ -z "$base" || "$base" == "-1" ]]; then
      caps_unenforced="${caps_unenforced:+$caps_unenforced,}$name:no-baseline"
      echo "  $name: now ${pct}% ($src) but no fleet-up baseline — cap UNENFORCED (run: usage.sh snapshot fleet-up)"; continue
    fi
    if [[ "$name" != "claude" && -n "$base_src" && "$base_src" != "$src" ]]; then
      # A proxy baseline compared against a scrape reading is not a comparison.
      caps_unenforced="${caps_unenforced:+$caps_unenforced,}$name:src-changed"
      echo "  $name: source changed ($base_src -> $src) — cap UNENFORCED (re-snapshot fleet-up)"; continue
    fi
    used=$(( pct - base ))
    if (( used < 0 )); then
      # A negative delta means the baseline is NOT comparable: either the weekly
      # window reset since fleet-up, or the baseline came from a frozen payload.
      # Keeping it would UNDER-report growth and quietly widen the envelope.
      caps_unenforced="${caps_unenforced:+$caps_unenforced,}$name:baseline-stale"
      echo "  $name: now ${pct}% < baseline ${base}% — baseline STALE — cap UNENFORCED (re-snapshot fleet-up)"; continue
    fi
    if (( used >= HL_WEEKLY_ENVELOPE_PTS )); then
      if [[ "$name" == "claude" ]]; then
        echo "  claude weekly: +${used}pts >= ${HL_WEEKLY_ENVELOPE_PTS} -> HALT"
        verdict="HALT"
      else
        # A vendor THROTTLE is a GROWTH verdict (delta from baseline), NOT
        # exhaustion. Printing only the delta makes the line unreadable: a
        # vendor can show +27pts of growth while sitting at 43% against a 75%
        # tap — i.e. real headroom, and the growth was the CORRECT response to
        # another vendor tapping. State the absolute too, or loops ease off a
        # healthy vendor and push the work onto Claude for no budget reason.
        local head=$(( HL_VENDOR_TAP_WEEKLY_PCT - pct ))
        if (( head > 0 )); then
          echo "  $name: +${used}pts >= ${HL_WEEKLY_ENVELOPE_PTS} -> THROTTLE [growth] (absolute ${pct}% vs ${HL_VENDOR_TAP_WEEKLY_PCT}% tap: ${head}pts headroom — ease off, do NOT stop)"
        else
          echo "  $name: +${used}pts -> THROTTLE [growth] (absolute ${pct}% AT/OVER the ${HL_VENDOR_TAP_WEEKLY_PCT}% tap — stop routing here)"
        fi
      fi
    else
      echo "  $name: +${used}pts ($src)"
    fi
  done

  # Weekly-ABSOLUTE gate — a HARD stop. Unlike the growth HALT above (delta vs
  # baseline), this fires on the raw account-wide weekly %, so a fleet launched
  # late in an already-hot week still stops.
  if [[ "$week" == "-1" ]]; then
    meter_unknown=1; claude_broken="${claude_broken:+$claude_broken+}weekly"
    echo "  claude weekly-abs: unreadable — holding posture"
  elif (( week >= HL_WEEKLY_HALT_ABS_PCT )); then
    weekly_abs_halt=1
    echo "  claude weekly-abs: ${week}% used (gate ${HL_WEEKLY_HALT_ABS_PCT}%) -> WIND-DOWN (weekly ceiling)"
  else
    echo "  claude weekly-abs: ${week}% used (gate ${HL_WEEKLY_HALT_ABS_PCT}%)"
  fi

  # CI minutes. On a private repo these are billed, and a busy fleet can exhaust
  # them. They reset MONTHLY, so this does NOT self-heal like 5h pacing: at the
  # ceiling the fleet winds down and a HUMAN decides when to resume.
  ci_scrape >/dev/null 2>&1 || true
  set -- $(read_ci_usage)
  local ci_pct="${1:--1}" ci_rem="${2:--1}" ci_src="${5:-unknown}"
  if [[ "$ci_src" == "unknown" || "$ci_pct" == "-1" ]]; then
    echo "  ci-minutes: unknown (billing needs the 'user' scope, and no run data to estimate from) — not gating"
    unmetered_raise ci-minutes "unknown" "CI minutes unmetered" \
      "The governor cannot read GitHub Actions minutes, so the ${HL_CI_USED_MAX_PCT}% CI ceiling is UNENFORCED. Every PR the fleet opens burns minutes nothing is counting, and CI minutes reset monthly, so an overrun does not self-heal. The fleet is NOT being stopped for this." \
      "Add the 'user' scope|run gh auth refresh -s user; the billing API becomes readable and the ceiling enforces again" \
      "Leave it unmetered|the fleet keeps opening PRs with no minute accounting; ask again only if the cause changes"
  elif (( ci_pct >= HL_CI_USED_MAX_PCT )); then
    ci_halt=1
    unmetered_clear ci-minutes
    echo "  ci-minutes: ${ci_pct}% used (${ci_rem} min left) >= ${HL_CI_USED_MAX_PCT}% -> WIND-DOWN (CI ceiling) [${ci_src}]"
  else
    unmetered_clear ci-minutes
    echo "  ci-minutes: ${ci_pct}% used (${ci_rem} min left) [${ci_src}]"
  fi

  # --- the raise pass: one ask per FAMILY of unreadable meters ---------------
  # Collapsed on purpose. Four separate "no baseline" questions is the noise
  # that teaches a human to ignore the channel.
  if [[ -n "$claude_broken" ]]; then
    unmetered_raise claude-meter "$claude_broken" "Claude meter unreadable" \
      "The Claude usage meter is unreadable (${claude_broken}), so the fleet own hard budget is UNENFORCED: the 5h pacing gate and the ${HL_WEEKLY_HALT_ABS_PCT}% weekly ceiling both have nothing to read. The governor is holding posture (UNKNOWN blocks any auto re-up) but it is NOT winding the fleet down, so live sessions keep spending against a ceiling nobody is measuring. Usual cause: no live Claude session is rendering a statusline, or the exporter wrapper is missing." \
      "Reinstall the exporter|run setup.sh exporter and keep one Claude session live; the meter refreshes every ~10s" \
      "Wind the fleet down|treat an unreadable hard budget as a stop rather than a hold, until the meter is back"
  else
    unmetered_clear claude-meter
  fi
  if [[ -n "$vendors_broken" ]]; then
    unmetered_raise vendor-meters "$vendors_broken" "Vendor meters unreadable" \
      "These vendor quota meters cannot be read: ${vendors_broken}. Their taps are UNENFORCED, so loops may keep routing work to a vendor that is already exhausted — which fails at dispatch time inside a loop nobody is watching. The fleet is NOT being stopped for this." \
      "Re-scrape now|run usage.sh vendor-scrape --force and check the vendor CLIs are authenticated" \
      "Route to Claude instead|quarantine the unreadable vendors so loops fall back to Claude subagents on the shared budget"
  else
    unmetered_clear vendor-meters
  fi
  if [[ -n "$caps_unenforced" ]]; then
    unmetered_raise baselines "$caps_unenforced" "Budget caps unenforced" \
      "The fleet-up baseline is missing or stale for: ${caps_unenforced}. Without a baseline the governor can report a LEVEL but not GROWTH, so the fleet share of the account budget is unknowable and the envelope cap silently stops applying." \
      "Re-baseline now|run usage.sh snapshot fleet-up; the envelope cap arms again from this moment" \
      "Accept level-only reporting|the governor keeps reporting absolute meters with no fleet attribution"
  fi

  # --- verdict --------------------------------------------------------------
  # ORDER MATTERS. The ceilings that do not self-heal outrank pacing, and an
  # unreadable hard budget outranks a clean OK: reporting OK on a meter you
  # cannot read is how a fleet auto-re-ups straight into a wall.
  local final
  if   (( weekly_abs_halt )); then final="WIND-DOWN (weekly-halt at weekly-abs >= ${HL_WEEKLY_HALT_ABS_PCT}%)"
  elif (( ci_halt ));         then final="WIND-DOWN (ci-halt at CI >= ${HL_CI_USED_MAX_PCT}%)"
  elif [[ "$verdict" == "HALT" ]];  then final="WIND-DOWN (halt)"
  elif (( meter_unknown ));   then final="UNKNOWN (Claude meter unreadable: do not re-up)"
  elif [[ "$verdict" == "PAUSE" ]]; then final="WIND-DOWN (pacing) resets_at=${five_reset}"
  else final="OK"
  fi
  if (( UNMETERED_COUNT )); then
    echo "UNMETERED (${UNMETERED_COUNT}): ${UNMETERED_CHIPS}"
    final="$final [unmetered: ${UNMETERED_COUNT}]"
  fi
  echo "VERDICT: $final"
}

# ------------------------------------------------------------------ exporter
cmd_install_exporter() { # idempotent: wrap the user statusline with a tee
  local exporter_version="v1" wrap="$HOME/.claude/statusline-tee.sh" settings="$HOME/.claude/settings.json"
  local wrap_dir old_version old_label backup tmp action
  wrap_dir="$(dirname "$wrap")"
  mkdir -p "$wrap_dir" "$HL_CACHE" "$HL_SESSIONS_DIR"

  if [[ ! -f "$wrap" ]]; then
    action="installed"
  else
    old_version="$(awk '/^# herd-loop-statusline-tee v[0-9]+$/ { print $3; exit }' "$wrap" 2>/dev/null || true)"
    if [[ "$old_version" == "$exporter_version" ]]; then
      echo "install-exporter: wrapper already current ($exporter_version)"
      action="current"
    else
      old_label="${old_version:-unversioned}"
      backup="$wrap.bak-$old_label"
      [[ -e "$backup" ]] && backup="$backup.$(date +%s)"
      cp -p "$wrap" "$backup" || { echo "install-exporter: could not back up the existing wrapper; leaving it alone" >&2; return 1; }
      action="refreshed"
    fi
  fi

  if [[ "$action" != "current" ]]; then
    tmp="$(mktemp "$wrap_dir/.statusline-tee.tmp.XXXXXX")" || { echo "install-exporter: mktemp failed" >&2; return 1; }
    # The cache path is baked in at install time: the wrapper runs from the
    # Claude statusline hook, which has no herd-loop config in scope.
    cat > "$tmp" <<EOS
#!/bin/bash
# herd-loop-statusline-tee v1
# Tee the Claude Code statusline JSON (it carries rate_limits) so the cost
# governor has a real budget to read.
#
# INVARIANT: the payload MUST pass through to the renderer unchanged, and any
# failure here MUST be silent. A broken statusline blinds the governor AND
# breaks the human status bar, which is how a well-meant meter gets ripped out.
HL_CACHE="$HL_CACHE"
payload="\$(cat)"

# ATOMIC write (tmp + rename). Every live session rewrites this file every ~10s,
# so a plain redirect leaves a window where the governor reads a half-written
# file and reports the weekly meter as unreadable. Benign far from the ceiling,
# but an unreadable weekly NEAR it means the one stop that does not self-heal
# silently never fires. rename(2) is atomic within a filesystem: readers see the
# old file or the new one, never a partial. \$\$ keeps sessions off each other.
_meter_tmp="\$HL_CACHE/.claude-usage.\$\$.tmp"
if printf '%s' "\$payload" > "\$_meter_tmp" 2>/dev/null; then
  mv -f "\$_meter_tmp" "\$HL_CACHE/claude-usage.json" 2>/dev/null || rm -f "\$_meter_tmp" 2>/dev/null
else
  rm -f "\$_meter_tmp" 2>/dev/null
fi

# A PER-SESSION snapshot as well. The shared file above is a single slot that
# whichever session wrote last owns, so it can only ever carry account-wide
# rate_limits — never per-loop spend. These per-session records are what make
# "which loop is burning the budget" answerable at all.
printf '%s' "\$payload" | HL_CACHE="\$HL_CACHE" python3 -c '
import json, os, sys, time, pathlib, re
try:
    d = json.load(sys.stdin)
    sid = d.get("session_id") or "unknown"
    out = pathlib.Path(os.environ["HL_CACHE"]) / "sessions"
    out.mkdir(parents=True, exist_ok=True)
    cost = d.get("cost") or {}
    cw = d.get("context_window") or {}
    rec = {
        "ts": int(time.time()),
        "session_id": sid,
        "model": (d.get("model") or {}).get("id"),
        "effort": (d.get("effort") or {}).get("level"),
        "cost_usd": cost.get("total_cost_usd"),
        "in_tokens": cw.get("total_input_tokens"),
        "out_tokens": cw.get("total_output_tokens"),
        "ctx_pct": cw.get("used_percentage"),
        "cwd": d.get("cwd"),
        "rate_limits": d.get("rate_limits"),
    }
    if re.fullmatch(r"[A-Za-z0-9_-]{1,128}", sid):
        (out / (sid + ".json")).write_text(json.dumps(rec))
except Exception:
    pass
' 2>/dev/null || true

# Hand the payload to whatever actually renders your status line. Replace this
# line if you use something other than ccstatusline.
printf '%s' "\$payload" | npx -y ccstatusline@latest
EOS
    chmod +x "$tmp" && mv -f "$tmp" "$wrap" || { rm -f "$tmp"; echo "install-exporter: could not install the wrapper" >&2; return 1; }
    if [[ "$action" == "refreshed" ]]; then
      echo "install-exporter: refreshed wrapper ${old_label} -> ${exporter_version} (backup: $backup)"
    else
      echo "install-exporter: installed wrapper $exporter_version"
    fi
  fi

  [[ -f "$settings" ]] || printf '{}\n' > "$settings"
  python3 - "$settings" "$wrap" <<'EOF'
import json, sys
p, wrap = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(p))
except Exception:
    d = {}
sl = d.setdefault("statusLine", {"type": "command"})
if sl.get("command") != wrap:
    previous = sl.get("command")
    sl["command"] = wrap
    json.dump(d, open(p, "w"), indent=2)
    print("statusLine wrapped ->", wrap)
    if previous:
        print("NOTE: your previous statusline command was:", previous)
        print("      the wrapper ends by piping to ccstatusline — edit it if you used something else")
else:
    print("exporter already installed")
EOF
}

usage() {
  cat <<'EOF'
usage.sh — the herd-loop cost governor

  usage.sh claude               session(5h)% + weekly% + reset times + meter age
  usage.sh snapshot <label>     baseline every subscription (run at EVERY fleet-up)
  usage.sh governor             the verdict: OK | UNKNOWN | WIND-DOWN (pacing) |
                                WIND-DOWN (halt) | WIND-DOWN (weekly-halt) |
                                WIND-DOWN (ci-halt), plus an UNMETERED line naming
                                every budget nobody is counting
  usage.sh install-exporter     wrap the Claude statusline so the meter exists
  usage.sh vendors              per-vendor used% from the scrape cache
  usage.sh vendor-scrape [--force]   re-read the vendor CLI quota screens (TTL-guarded)
  usage.sh vendor-ok <name>     exit 0 = route here · 1 = tapped or quarantined
  usage.sh vendor-availability  write the file loops read for routing decisions
  usage.sh vendor-priority      rank usable vendors by headroom; name tapped ones
  usage.sh ci-minutes [--force] GitHub Actions minutes used / included
  usage.sh ci-ok                exit 0 = fine to run CI · 1 = throttle
  usage.sh ci-availability      write the CI throttle file loops read
EOF
}

case "${1:-}" in
  claude)              cmd_claude ;;
  snapshot)            shift; cmd_snapshot "$@" ;;
  governor)            cmd_governor ;;
  install-exporter)    cmd_install_exporter ;;
  vendors)             cmd_vendors ;;
  vendor-scrape)       shift; cmd_vendor_scrape "$@" ;;
  vendor-ok)           shift; cmd_vendor_ok "$@" ;;
  vendor-availability) cmd_vendor_availability ;;
  vendor-priority)     cmd_vendor_priority ;;
  ci-minutes)          shift; cmd_ci_minutes "$@" ;;
  ci-ok)               cmd_ci_ok ;;
  ci-availability)     cmd_ci_availability ;;
  ""|-h|--help|help)   usage ;;
  *) usage; exit 1 ;;
esac
