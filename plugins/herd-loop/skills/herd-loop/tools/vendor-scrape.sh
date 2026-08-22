#!/usr/bin/env bash
# vendor-scrape.sh — read REAL quota out of the vendor CLIs.
#
# The vendor CLIs expose usage ONLY behind an interactive TUI slash command:
# no shell flag, no cached file. Worse, the obvious non-interactive route is a
# trap — passing the usage command through a --print style flag makes the CLI
# treat it as a PROMPT and BURN quota to answer it. So we do the awkward thing
# on purpose: spawn a throwaway herdr pane, run the CLI, send its read-only
# usage command, scrape the rendered screen, and close the pane.
#
# FULL-WIDTH matters. A narrow pane makes some CLIs render a compact status
# screen that OMITS the weekly line — the exact number the tap gate needs.
#
# Which command is read-only differs per CLI and getting it wrong costs money
# (one CLI /usage SPENDS a limit reset while its /status is free), so the
# command per vendor comes from hl_vendor_spec, never from a guess here.
#
# Output: $VENDOR_USAGE_FILE with per-vendor weekly USED% (a screen reporting
# "NN% left" is normalized to 100-NN, which is why each vendor declares a mode —
# reading one direction as the other inverts the gate).
#
# Frugal: cached for $VENDOR_SCRAPE_TTL_MIN (default 45). Spawning and closing a
# pane per vendor is the cost, so do NOT call this every tick without the guard.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/config.sh"

OUT="${VENDOR_USAGE_FILE:-$HL_CACHE/vendor-usage.json}"
TTL_MIN="${VENDOR_SCRAPE_TTL_MIN:-45}"
SCRATCH="${TMPDIR:-/tmp}/herd-loop-vendor-meter-$HL_PROJECT"
mkdir -p "$HL_CACHE" "$SCRATCH"

log() { echo "[vendor-scrape] $*" >&2; }

[[ -n "$HL_VENDORS" ]] || { log "no vendors configured"; printf '{}\n' > "$OUT"; cat "$OUT"; exit 0; }

# --- freshness guard ---------------------------------------------------------
FORCE=0; [[ "${1:-}" == "--force" ]] && FORCE=1
if [[ "$FORCE" == 0 && -f "$OUT" ]]; then
  age_min="$(python3 - "$OUT" <<'PY'
import json, sys, time
try:
    d = json.load(open(sys.argv[1])); ts = d.get("epoch", 0)
    print(int((time.time() - ts) / 60) if ts else 99999)
except Exception:
    print(99999)
PY
)"
  if [[ "$age_min" -lt "$TTL_MIN" ]]; then
    log "cache fresh (${age_min}m < ${TTL_MIN}m) — skipping (use --force to override)"
    cat "$OUT"; exit 0
  fi
fi

command -v herdr >/dev/null 2>&1 || { log "herdr not found — cannot scrape"; exit 3; }

# --- workspace: the caller window, else the busiest one ----------------------
WS="${HERDR_PANE_ID%%:*}"
if [[ -z "$WS" || "$WS" == "${HERDR_PANE_ID:-}" ]]; then
  WS="$(herdr pane list 2>/dev/null | python3 -c "
import sys, json, collections
ps = json.load(sys.stdin)['result']['panes']
c = collections.Counter(p['pane_id'].split(':')[0] for p in ps)
print(c.most_common(1)[0][0] if c else 'w1')" 2>/dev/null || echo w1)"
fi
log "meter workspace=$WS"

wait_for() { # <pane> <regex> <secs> — poll the visible buffer until it matches
  local pane="$1" re="$2" max="$3" i=0
  while (( i < max )); do
    herdr pane read "$pane" --source visible 2>/dev/null | grep -qE "$re" && return 0
    sleep 2; i=$((i+2))
  done
  return 1
}

scrape_one() { # <vendor> <cli> <ready_re> <usage_cmd> <metric_re> -> dump path or ""
  local vendor="$1" cli="$2" ready_re="$3" usage_cmd="$4" metric_re="$5"
  local raw="$SCRATCH/$vendor.txt"; : > "$raw"
  local out tab pane
  out="$(herdr tab create --workspace "$WS" --cwd "$SCRATCH" --label "VMETER-$vendor" --no-focus 2>/dev/null)"
  pane="$(echo "$out" | python3 -c 'import sys,json;print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])' 2>/dev/null)"
  tab="$(echo "$out"  | python3 -c 'import sys,json;print(json.load(sys.stdin)["result"]["tab"]["tab_id"])' 2>/dev/null)"
  [[ -z "$pane" ]] && { log "$vendor: could not create a meter pane"; echo ""; return; }
  # A freshly created pane shell may not accept input for a beat; sending the
  # CLI too early drops it silently. Settle, launch, and retry once if the
  # banner never appears.
  sleep 3
  herdr pane run "$pane" "$cli" >/dev/null 2>&1
  if ! wait_for "$pane" "$ready_re" 30; then
    log "$vendor: CLI banner not seen — relaunching once"
    herdr pane run "$pane" "$cli" >/dev/null 2>&1
    if ! wait_for "$pane" "$ready_re" 30; then
      log "$vendor: CLI never became ready (no /$ready_re/)"
      herdr tab close "$tab" >/dev/null 2>&1; echo ""; return
    fi
  fi
  herdr pane run "$pane" "$usage_cmd" >/dev/null 2>&1
  if ! wait_for "$pane" "$metric_re" 20; then
    herdr pane run "$pane" "$usage_cmd" >/dev/null 2>&1     # a stability race can drop the first send
    wait_for "$pane" "$metric_re" 15 || log "$vendor: metric line /$metric_re/ never rendered"
  fi
  herdr pane read "$pane" --source visible 2>/dev/null > "$raw"
  herdr tab close "$tab" >/dev/null 2>&1 || herdr pane close "$pane" >/dev/null 2>&1
  echo "$raw"
}

MANIFEST="$SCRATCH/manifest.tsv"
: > "$MANIFEST"
for v in $HL_VENDORS; do
  IFS=$'\t' read -r cli ready ucmd metric mode <<< "$(hl_vendor_spec "$v")"
  if ! command -v "$cli" >/dev/null 2>&1; then
    log "$v: CLI '$cli' not on PATH — skipping"
    printf '%s\t%s\t\n' "$v" "$mode" >> "$MANIFEST"
    continue
  fi
  log "scraping $v…"
  raw="$(scrape_one "$v" "$cli" "$ready" "$ucmd" "$metric")"
  printf '%s\t%s\t%s\n' "$v" "$mode" "$raw" >> "$MANIFEST"
done

python3 - "$OUT" "$MANIFEST" <<'PY'
import json, re, sys, time

out_path, manifest = sys.argv[1], sys.argv[2]
res = {"epoch": int(time.time()), "source": "vendor-scrape (herdr TUI)"}

def read(p):
    try:
        return open(p, encoding="utf-8", errors="replace").read()
    except Exception:
        return ""

# Percentages on these screens carry a DIRECTION that the number itself does not
# reveal: "Weekly limit: 12%" means 12 used on one CLI and 12 remaining on
# another. Reading one as the other turns a nearly exhausted vendor into a nearly
# free one, so the direction is declared per vendor and applied here.
def pick(text, label, mode):
    i = text.find(label)
    if i == -1:
        return None
    m = re.search(r"(\d{1,3}(?:\.\d+)?)\s*%", text[i:i + 220])
    if not m:
        return None
    value = float(m.group(1))
    if mode == "percent-left" or re.search(r"%\s*(left|remaining)", text[i:i + 220], re.I):
        value = 100.0 - value
    return round(value, 2)

for line in open(manifest):
    parts = line.rstrip("\n").split("\t")
    if len(parts) < 3:
        continue
    name, mode, raw_path = parts[0], parts[1], parts[2]
    text = read(raw_path) if raw_path else ""
    if not text:
        res[name] = {"weekly_used_pct": None, "source": "unreadable"}
        continue
    weekly = None
    for label in ("Weekly limit", "Weekly Limit", "Weekly"):
        weekly = pick(text, label, mode)
        if weekly is not None:
            break
    five = None
    for label in ("Five Hour Limit", "5h limit", "5-hour", "Five Hour"):
        five = pick(text, label, mode)
        if five is not None:
            break
    if weekly is None and five is None:
        res[name] = {"weekly_used_pct": None, "source": "unreadable"}
    else:
        res[name] = {"weekly_used_pct": weekly, "five_h_used_pct": five, "source": "scrape"}

with open(out_path, "w") as fh:
    json.dump(res, fh, indent=2)
print(json.dumps(res, indent=2))
PY
