#!/usr/bin/env bash
# launch.sh — fleet mechanics: deploy WRITER / REVIEW / SHIP into labeled herdr
# tabs, each in its own long-living git worktree, fully idempotent.
#
# THE INTENDED FLOW: a human, or a fresh Claude session with ZERO prior context,
# runs `up` and gets the whole fleet. `up` again later starts only what is
# missing. No state lives in any conversation — tracking is in panes.tsv, work
# state in each loop state.json, shared state on GitHub labels. That is what
# makes the fleet survivable across session expiry, context compaction and a
# closed laptop.
#
# Design notes:
# - Must run inside herdr (HERDR_ENV=1); tab/pane ops go through the herdr CLI.
#   `herdr tab create` returns the tab root pane id directly.
# - Worktrees are SIBLINGS of the main checkout (configurable worktreeRoot), so
#   the project test runner and linters do not recurse into them. Each is
#   LONG-LIVING and self-contained: its own branch <default>_<loop> (never the
#   literal default branch, which belongs to the operator) and a REAL dependency
#   install, no node_modules symlink.
# - <default>_<loop> carries that loop telemetry commits. It is NEVER reset,
#   only merged: origin/<default> in, PR back out at wind-down.
# - macOS system bash 3.2 safe: no arrays, no mapfile.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/config.sh"

# FLEET VERSION. A cold CNC — after a restart, an expiry, or a context
# compaction — builds its entire model of the fleet from this plus the skill. It
# needs to know which generation it is driving; a fresh session reading stale
# instructions is how a removed loop gets re-spawned.
FLEET_VERSION="1.0"
FLEET_VERSION_NAME="generic port: config-driven loops, no device assumptions"

WIND_DOWN_TIMEOUT="${WIND_DOWN_TIMEOUT:-180}"   # seconds to await a SAFE_STOP ack

die() { echo "herd-loop: $*" >&2; exit 1; }

# ------------------------------------------------------------------ worktrees
# Where does the long-living loop branch already exist? Prints local|origin|none.
#
# WHY BOTH: <default>_<loop> is checked out ONLY inside that loop worktree, so
# the MAIN checkout normally has NO local refs/heads/<default>_<loop> — the
# branch lives at refs/remotes/origin/. Testing only refs/heads/ reports "none"
# for a branch carrying hundreds of telemetry commits, and the caller then
# creates it fresh from origin/<default>, orphaning that whole history and
# making the loop next push a non-fast-forward it must repair by hand.
branch_location() {
  local b="$1"
  if git -C "$HL_ROOT" show-ref --verify --quiet "refs/heads/$b"; then echo local
  elif git -C "$HL_ROOT" show-ref --verify --quiet "refs/remotes/origin/$b"; then echo origin
  else echo none; fi
}

run_install() { # run_install <worktree>
  [[ -n "$HL_INSTALL_CMD" ]] || return 0
  echo "installing dependencies in $1 ($HL_INSTALL_CMD)"
  ( cd "$1" && eval "$HL_INSTALL_CMD" ) || \
    echo "warning: install failed in $1 — the loop may not be able to run its checks" >&2
}

ensure_worktree() { # ensure_worktree <loop>
  local loop="$1" wt branch head where
  wt="$(hl_worktree_path "$loop")"; branch="$(hl_loop_branch "$loop")"
  git -C "$HL_ROOT" fetch origin -q 2>/dev/null || true
  where="$(branch_location "$branch")"
  if [[ ! -d "$wt" ]]; then
    case "$where" in
      local)
        echo "creating worktree $wt (attaching existing branch $branch — telemetry preserved)"
        git -C "$HL_ROOT" worktree add "$wt" "$branch" || die "worktree add failed for $loop"
        git -C "$wt" merge --no-edit "origin/$HL_DEFAULT_BRANCH" >/dev/null 2>&1 || \
          echo "warning: merging origin/$HL_DEFAULT_BRANCH into $branch needs attention in $wt" >&2
        ;;
      origin)
        echo "creating worktree $wt (tracking origin/$branch — telemetry preserved)"
        git -C "$HL_ROOT" worktree add -b "$branch" "$wt" "origin/$branch" || die "worktree add failed for $loop"
        git -C "$wt" merge --no-edit "origin/$HL_DEFAULT_BRANCH" >/dev/null 2>&1 || \
          echo "warning: merging origin/$HL_DEFAULT_BRANCH into $branch needs attention in $wt" >&2
        ;;
      *)
        echo "creating worktree $wt (new long-living branch $branch from origin/$HL_DEFAULT_BRANCH)"
        git -C "$HL_ROOT" worktree add -b "$branch" "$wt" "origin/$HL_DEFAULT_BRANCH" || \
          git -C "$HL_ROOT" worktree add -b "$branch" "$wt" "$HL_DEFAULT_BRANCH" || \
          die "worktree add failed for $loop"
        ;;
    esac
  else
    head="$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null || echo "")"
    if [[ "$head" != "$branch" ]]; then
      # Migrate a legacy detached/other checkout onto the long-living branch —
      # but ONLY when clean. Never clobber live work to satisfy a convention.
      if [[ -z "$(git -C "$wt" status --porcelain)" ]]; then
        echo "migrating $wt onto long-living branch $branch"
        case "$where" in
          local)  git -C "$wt" checkout "$branch" ;;
          origin) git -C "$wt" checkout -b "$branch" "origin/$branch" ;;
          *)      git -C "$wt" checkout -b "$branch" "origin/$HL_DEFAULT_BRANCH" ;;
        esac
        git -C "$wt" merge --no-edit "origin/$HL_DEFAULT_BRANCH" >/dev/null 2>&1 || true
      else
        echo "warning: $wt is not on $branch and has uncommitted changes — leaving as-is" >&2
      fi
    elif [[ -z "$(git -C "$wt" status --porcelain)" ]]; then
      # The charter is read from the plugin, but the CODE the loop reasons about
      # is this worktree. Syncing it is how a loop stops working against a stale
      # tree; the session cannot notice that on its own.
      git -C "$wt" merge --no-edit "origin/$HL_DEFAULT_BRANCH" >/dev/null 2>&1 || \
        echo "warning: merging origin/$HL_DEFAULT_BRANCH into $branch needs attention in $wt" >&2
    else
      echo "warning: $wt has uncommitted changes — not merging origin/$HL_DEFAULT_BRANCH" >&2
    fi
  fi

  # Self-contained dependencies. A symlinked module tree makes two worktrees
  # share one install, so a branch mid-dependency-change silently breaks the
  # other loop checks.
  if [[ -L "$wt/node_modules" ]]; then
    echo "replacing legacy node_modules symlink in $wt with a real install"
    rm -f "$wt/node_modules"
  fi
  if [[ -n "$HL_INSTALL_CMD" && ! -d "$wt/node_modules" && "$HL_INSTALL_CMD" == *install* ]]; then
    run_install "$wt"
  fi
  mkdir -p "$HL_CACHE/$loop"
}

# ------------------------------------------------------------------ tabs/panes
live_panes() {
  herdr pane list 2>/dev/null | python3 -c \
    'import sys,json; print("\n".join(p["pane_id"] for p in json.load(sys.stdin)["result"]["panes"]))' 2>/dev/null || true
}

tracked_pane() { # <loop> -> pane id if tracked AND alive, else "" (prunes dead rows)
  [[ -f "$HL_PANES_FILE" ]] || { echo ""; return; }
  local pane live
  pane="$(awk -F'\t' -v l="$1" '$2==l {print $1; exit}' "$HL_PANES_FILE")"
  [[ -n "$pane" ]] || { echo ""; return; }
  live="$(live_panes)"
  if grep -qx "$pane" <<< "$live"; then echo "$pane"; else
    awk -F'\t' -v l="$1" '$2!=l' "$HL_PANES_FILE" > "$HL_PANES_FILE.tmp" && mv "$HL_PANES_FILE.tmp" "$HL_PANES_FILE"
    echo ""
  fi
}

# tracked_pane() prunes a dead row as a side effect. That is right for the
# act-on-it paths, but a --dry-run must not mutate fleet state just by looking.
tracked_pane_probe() {
  [[ -f "$HL_PANES_FILE" ]] || { echo ""; return; }
  local pane live
  pane="$(awk -F'\t' -v l="$1" '$2==l {print $1; exit}' "$HL_PANES_FILE")"
  [[ -n "$pane" ]] || { echo ""; return; }
  live="$(live_panes)"
  if grep -qx "$pane" <<< "$live"; then echo "$pane"; else echo ""; fi
}

find_or_create_tab() { # <label> <cwd> -> "<tab_id> <pane_id>"
  local label="$1" cwd="$2" ws="${HERDR_PANE_ID%%:*}" tab pane out
  tab="$(herdr tab list --workspace "$ws" 2>/dev/null | LABEL="$label" python3 -c "
import sys, json, os
label = os.environ['LABEL']
for t in json.load(sys.stdin)['result']['tabs']:
    if t['label'] == label:
        print(t['tab_id']); break" 2>/dev/null || true)"
  if [[ -n "$tab" ]]; then
    pane="$(herdr pane list | TAB="$tab" python3 -c "
import sys, json, os
tab = os.environ['TAB']
for p in json.load(sys.stdin)['result']['panes']:
    if p['tab_id'] == tab:
        print(p['pane_id']); break")"
  else
    out="$(herdr tab create --workspace "$ws" --cwd "$cwd" --label "$label" --no-focus)"
    tab="$(echo "$out" | hl_json_get 'd["result"]["tab"]["tab_id"]')"
    pane="$(echo "$out" | hl_json_get 'd["result"]["root_pane"]["pane_id"]')"
  fi
  [[ -n "$tab" && -n "$pane" ]] || die "could not find or create tab '$label'"
  echo "$tab $pane"
}

wait_ready() { # output-stability polling: the TUI is up when its frame stops changing
  local pane="$1" prev="" cur="" tries=0
  sleep 4
  while (( tries < 15 )); do
    cur="$(herdr pane read "$pane" --source visible 2>/dev/null || true)"
    if [[ -n "$cur" && "$cur" == "$prev" ]]; then return 0; fi
    prev="$cur"; tries=$((tries+1)); sleep 3
  done
  return 1
}

bootstrap_prompt() { # <loop>
  local loop="$1" charter="$HL_SKILL_DIR/loops/$1.md" p vision=""
  [[ -n "${HL_VISION_FILE:-}" && -f "$HL_ROOT/$HL_VISION_FILE" ]] && vision="$(cat "$HL_ROOT/$HL_VISION_FILE")"
  if [[ "$loop" == "ask" ]]; then
    p="/loop You are the ASK channel of herd-loop for the project '$HL_PROJECT'. Read and follow your charter at $charter, and read the project config at $HL_CONFIG. IMPORTANT: the launcher has AUTO-ACTIVATED the Remote Control channel on this pane (it ran /remote-control for you). That only OPENS the channel — the operator still attaches a device by opening the session URL shown in this pane. You CANNOT verify whether a device is attached (there is no programmatic check), so keep rc_connected:false in $HL_CACHE/ask/state.json and NEVER assert true on your own. Until a device is attached your questions also land in this terminal. Do NOT arm a Monitor (they leak) — you drain the queue and exit. Re-read your charter after any context compaction."
  else
    p="/loop You are the ${loop} loop of herd-loop for the project '$HL_PROJECT'. Read and follow your charter at $charter, and read the project config at $HL_CONFIG — it defines your check commands, queue labels, and telemetry paths. Your worktree is $(hl_worktree_path "$loop") on branch $(hl_loop_branch "$loop"). Re-read both after any context compaction."
  fi
  if [[ -n "$vision" ]]; then
    p+=$'\n\n--- PROJECT VISION (the north star — read and align to it) ---\n'
    p+="$vision"
  fi
  p+=$'\n\nBegin.'
  printf '%s' "$p"
}

launch_loop() { # <loop>
  local loop="$1" wt tab pane existing crewtab crewpane
  hl_valid_loop "$loop" || die "unknown loop '$loop' (loops: $HL_ALL_LOOPS)"
  existing="$(tracked_pane "$loop")"
  if [[ -n "$existing" ]]; then
    echo "$loop already running in pane $existing — skipping (use 'down $loop' first to restart)"
    return 0
  fi
  if hl_is_code_loop "$loop"; then
    ensure_worktree "$loop"
    wt="$(hl_worktree_path "$loop")"
    set -- $(find_or_create_tab "$(hl_loop_label "$loop")" "$wt"); tab="$1"; pane="$2"
    # Every loop gets a companion CREW tab so its vendor panes are visible and
    # killable as a group, instead of scattered across the workspace.
    set -- $(find_or_create_tab "$(hl_loop_label "$loop")-CREW" "$wt"); crewtab="$1"; crewpane="$2"
    herdr pane run "$pane" "cd \"$wt\" && HERD_CREW_TAB='$(hl_loop_label "$loop")-CREW' HERD_LOOP='$loop' HERD_LOOP_PROJECT='$HL_PROJECT' claude --model $(hl_loop_model "$loop") --effort $(hl_loop_effort "$loop")"
  else
    # ASK: no worktree, no crew, no vendors. It runs in the main checkout and
    # only drains the question queue.
    mkdir -p "$HL_CACHE/$loop"
    wt="$HL_ROOT"; crewtab="-"
    set -- $(find_or_create_tab "$(hl_loop_label "$loop")" "$wt"); tab="$1"; pane="$2"
    herdr pane run "$pane" "cd \"$wt\" && HERD_LOOP='$loop' HERD_LOOP_PROJECT='$HL_PROJECT' claude --model $(hl_loop_model "$loop") --effort $(hl_loop_effort "$loop")"
  fi
  if ! wait_ready "$pane"; then
    echo "warning: claude TUI not confirmed ready in $pane — sending bootstrap anyway" >&2
  fi
  # ASK: auto-activate Remote Control so nobody has to type a slash command.
  # Use the FULL command, never the /rc alias — the alias trips slash-command
  # autocomplete and Enter selects a menu item instead of submitting.
  if [[ "$loop" == "ask" ]]; then
    herdr pane run "$pane" "/remote-control" >/dev/null 2>&1 || true
    wait_ready "$pane" >/dev/null 2>&1 || true
  fi
  herdr pane run "$pane" "$(bootstrap_prompt "$loop")"
  # The boot prompt is multi-line, and herdr delivers a multi-line string as a
  # PASTE that stages in the composer WITHOUT submitting — it sits there as
  # "[Pasted text ...]" and the loop never starts. A follow-up empty send
  # submits whatever is staged; harmless if the first send already submitted.
  sleep 1
  herdr pane run "$pane" "" >/dev/null 2>&1 || true
  mkdir -p "$HL_CACHE"
  printf '%s\t%s\t%s\t%s\n' "$pane" "$loop" "$tab" "$crewtab" >> "$HL_PANES_FILE"
  echo "launched $loop → tab '$(hl_loop_label "$loop")' ($tab, pane $pane, crew $crewtab, worktree $wt)"
}

# ------------------------------------------------------------------ commands
cmd_up() {
  hl_require_herdr || exit 1
  echo "herd-loop v$FLEET_VERSION — $FLEET_VERSION_NAME"
  echo "project: $HL_PROJECT ($HL_ROOT) · base branch: $HL_DEFAULT_BRANCH"
  local targets="${*:-$HL_DEFAULT_LOOPS}" l

  echo; echo "refreshing the Claude usage meter exporter..."
  bash "$HERE/usage.sh" install-exporter || \
    echo "warning: exporter refresh failed; the cost governor may read nothing" >&2

  for l in $targets; do launch_loop "$l"; done

  # Baseline every subscription at launch. Without it the governor can report a
  # level but not GROWTH, so the fleet share of the account budget is unknowable
  # and the envelope cap silently stops being enforced.
  bash "$HERE/usage.sh" snapshot fleet-up >/dev/null 2>&1 || true

  if [[ -n "$HL_VENDORS" ]]; then
    echo; echo "checking vendor quota ($HL_VENDORS)…"
    bash "$HERE/usage.sh" vendor-availability >/dev/null 2>&1 || true
    bash "$HERE/usage.sh" vendor-priority 2>/dev/null || true
  fi

  echo
  echo "fleet is up. Type into any tab directly — operator input is priority zero."
  echo "ASK is NOT running: it is an on-demand channel, not a loop. The CNC spawns it"
  echo "via 'launch.sh ask' only when the question queue reaches $HL_ASK_SPAWN_THRESHOLD or a hard blocker"
  echo "lands, and tears it down when drained."
}

cmd_status() {
  echo "herd-loop v$FLEET_VERSION — $FLEET_VERSION_NAME"
  echo "project: $HL_PROJECT ($HL_ROOT) · base branch: $HL_DEFAULT_BRANCH"
  hl_require_herdr || exit 1
  local l pane hb crew
  for l in $HL_ALL_LOOPS; do
    pane="$(tracked_pane "$l")"
    if [[ -n "$pane" ]]; then
      echo "$l: RUNNING (pane $pane)"
      crew="$(awk -F'\t' -v l="$l" '$2==l {print $4; exit}' "$HL_PANES_FILE" 2>/dev/null)"
      [[ -n "${crew:-}" && "${crew:-}" != "-" ]] && echo "   crew tab: $crew"
    else
      echo "$l: not running"
    fi
    hb="$HL_CACHE/$l/$(date +%Y-%m-%d).jsonl"
    [[ -f "$hb" ]] && echo "   last heartbeat: $(tail -1 "$hb" | head -c 200)"
  done
  if command -v gh >/dev/null 2>&1; then
    echo
    echo "queues:"
    printf '   %-16s %s\n' "$HL_LABEL_QUEUE" "$(gh pr list --label "$HL_LABEL_QUEUE" --json number --jq 'length' 2>/dev/null || echo '?')"
    printf '   %-16s %s\n' "$HL_LABEL_PASS"  "$(gh pr list --label "$HL_LABEL_PASS"  --json number --jq 'length' 2>/dev/null || echo '?')"
    printf '   %-16s %s\n' "$HL_LABEL_FAIL"  "$(gh pr list --label "$HL_LABEL_FAIL"  --json number --jq 'length' 2>/dev/null || echo '?')"
    printf '   %-16s %s\n' "$HL_LABEL_BUILD" "$(gh issue list --label "$HL_LABEL_BUILD" --json number --jq 'length' 2>/dev/null || echo '?')"
  fi
  return 0
}

# The handshake: relay the order, then WAIT for the loop to touch its own ack
# file as its final act (park work, push WIP + telemetry, kill workers, write
# state.json + a final heartbeat). Never remove an agent without its ack.
wind_down_ack() { # <loop> <pane> -> 0 on ack, 1 on timeout
  local wl="$1" wpane="$2" ack="$HL_CACHE/$1/SAFE_STOP" waited=0 msg
  rm -f "$ack"
  if hl_is_code_loop "$wl"; then
    msg="WIND DOWN NOW (launcher down). Reach a SAFE STOP: finish or park the current task, push WIP + telemetry to $(hl_loop_branch "$wl"), kill and clean up your workers, write state.json + a final heartbeat, then acknowledge by running: touch $ack — your tab closes on that ack."
  else
    msg="WIND DOWN NOW (launcher down). Write a final state.json heartbeat and acknowledge by running: touch $ack — your tab closes on that ack. You have no telemetry or workers to flush. If you are mid-question, finish delivering the answer first, then ack."
  fi
  herdr pane run "$wpane" "$msg" >/dev/null 2>&1 || true
  # A loop that is mid-turn when the relay lands leaves the text UNSUBMITTED in
  # its composer: the order is never read, no ack ever comes, and `down` reports
  # a bogus NO ACK for a perfectly healthy loop. The empty send submits it.
  sleep 2
  herdr pane run "$wpane" "" >/dev/null 2>&1 || true
  printf 'waiting for %s SAFE_STOP ack (up to %ss) ' "$wl" "$WIND_DOWN_TIMEOUT"
  while (( waited < WIND_DOWN_TIMEOUT )); do
    [[ -f "$ack" ]] && { rm -f "$ack"; echo "— acked"; return 0; }
    sleep 5; waited=$((waited+5)); printf '.'
  done
  echo "— NO ACK"
  return 1
}

cmd_down() { # down [--force] [loop...]
  hl_require_herdr || exit 1
  local force=0
  if [[ "${1:-}" == "--force" ]]; then force=1; shift; fi
  [[ -f "$HL_PANES_FILE" ]] || { echo "nothing tracked"; return 0; }
  local targets="${*:-$HL_ALL_LOOPS}" tmp="$HL_PANES_FILE.tmp"
  : > "$tmp"
  while IFS=$'\t' read -r pane loop tab crew; do
    case " $targets " in
      *" $loop "*)
        if (( ! force )) && hl_valid_loop "$loop"; then
          if ! wind_down_ack "$loop" "$pane"; then
            echo "NOT closing $loop — no SAFE_STOP ack in ${WIND_DOWN_TIMEOUT}s (still running; check its pane, or 'down --force $loop')"
            printf '%s\t%s\t%s\t%s\n' "$pane" "$loop" "$tab" "${crew:-}" >> "$tmp"
            continue
          fi
        fi
        echo "closing $loop (tab ${tab:-?}, pane $pane${crew:+, crew $crew})"
        herdr tab close "${tab:-}" >/dev/null 2>&1 || herdr pane close "$pane" >/dev/null 2>&1 || true
        [[ -n "${crew:-}" && "${crew:-}" != "-" ]] && herdr tab close "$crew" >/dev/null 2>&1 || true
        ;;
      *) printf '%s\t%s\t%s\t%s\n' "$pane" "$loop" "$tab" "${crew:-}" >> "$tmp" ;;
    esac
  done < "$HL_PANES_FILE"
  mv "$tmp" "$HL_PANES_FILE"
}

cmd_rotate() { # rotate <loop> — a fresh pane for one loop (context rotation)
  hl_require_herdr || exit 1
  # NB: a name cmd_down `while read pane loop tab` will not clobber. Its read
  # vars are not local, so a plain `loop` here would be emptied by dynamic scope.
  local rot="${1:?usage: rotate <loop>}"
  hl_valid_loop "$rot" || die "unknown loop '$rot' (loops: $HL_ALL_LOOPS)"
  echo "rotating $rot (down → up, fresh pane)"
  cmd_down "$rot"
  sleep 1
  launch_loop "$rot"
}

cmd_adopt() { # adopt <loop> <pane_id> — track an already-running session
  hl_require_herdr || exit 1
  local loop="${1:?usage: adopt <loop> <pane_id>}" pane="${2:?usage: adopt <loop> <pane_id>}" tab
  hl_valid_loop "$loop" || die "unknown loop '$loop'"
  tab="$(herdr pane list | PANE="$pane" python3 -c "
import sys, json, os
pane = os.environ['PANE']
for p in json.load(sys.stdin)['result']['panes']:
    if p['pane_id'] == pane:
        print(p['tab_id']); break")"
  [[ -n "$tab" ]] || die "pane $pane not found"
  mkdir -p "$HL_CACHE"
  awk -F'\t' -v l="$loop" '$2!=l' "$HL_PANES_FILE" 2>/dev/null > "$HL_PANES_FILE.tmp" || true
  mv "$HL_PANES_FILE.tmp" "$HL_PANES_FILE" 2>/dev/null || true
  printf '%s\t%s\t%s\t-\n' "$pane" "$loop" "$tab" >> "$HL_PANES_FILE"
  herdr tab rename "$tab" "$(hl_loop_label "$loop")" >/dev/null 2>&1 || true
  echo "adopted $loop at pane $pane (tab $tab renamed to $(hl_loop_label "$loop"))"
}

# ------------------------------------------------------------------ reap
latest_heartbeat_file() {
  [[ -d "$HL_CACHE/$1" ]] || { echo ""; return; }
  # Filenames carry the LOCAL date, so around midnight "today" file may not
  # exist yet while yesterday is the newest real beat. Resolve by sort.
  find "$HL_CACHE/$1" -maxdepth 1 -type f -name '*.jsonl' 2>/dev/null | sort | tail -n 1
}

heartbeat_silence_minutes() { # <loop> -> "ok|<age_min>|<ts>|<path>" or "unknown|||<why>"
  local hb; hb="$(latest_heartbeat_file "$1")"
  if [[ -z "$hb" ]]; then printf 'unknown|||no heartbeat file\n'; return 0; fi
  python3 - "$hb" <<'PY'
import json, re, sys
from datetime import datetime, timezone

path = sys.argv[1]
raw = ""

def out(*parts):
    print("|".join(str(p).replace("|", " ") for p in parts))

try:
    with open(path, "r", encoding="utf-8") as fh:
        lines = [ln.strip() for ln in fh if ln.strip()]
    if not lines:
        out("unknown", "", "", "empty heartbeat file"); sys.exit(0)
    ts = json.loads(lines[-1]).get("ts")
    if not isinstance(ts, str) or not ts.strip():
        out("unknown", "", "", "missing ts"); sys.exit(0)
    raw = ts.strip()
    value = raw
    if value.endswith("Z"):
        value = value[:-1] + "+00:00"
    if re.search(r"[+-]\d{4}$", value):          # +0300 -> +03:00 for fromisoformat
        value = value[:-5] + value[-5:-2] + ":" + value[-2:]
    dt = datetime.fromisoformat(value)
    if dt.tzinfo is None:
        out("unknown", "", raw, "ts lacks timezone"); sys.exit(0)
    age = int((datetime.now(timezone.utc) - dt.astimezone(timezone.utc)).total_seconds() // 60)
    out("ok", age, raw, path)
except Exception as exc:
    # An unreadable ts is UNKNOWN, never "infinitely stale". Treating it as
    # stale would force-close a healthy loop on a parsing bug.
    out("unknown", "", raw, "unparseable ts in %s: %s" % (path, exc))
PY
}

cmd_reap() { # reap [--dry-run] [--include-stale] [--stale-mins N]
  # SIGNATURE A — PARKED: a loop reaches its context band, writes its own
  # SAFE_STOP ack as its final act, then waits for a replacement only an
  # external watcher can create. `status` calls it RUNNING because the pane
  # exists, so its queue freezes silently. Unambiguous, needs no model: ack
  # present WHILE the pane is tracked and alive. Auto-rotated, because the loop
  # already declared itself finished.
  #
  # SIGNATURE B — WEDGE: a /loop schedules its next wakeup as the LAST act of a
  # turn, so any error that aborts the turn earlier leaves the session with no
  # wakeup: pane alive, prompt empty, permanently unarmed. A has no ack to see
  # it. The only tell is a stale heartbeat beside a live pane.
  #
  # B is REPORT-ONLY by default and that asymmetry is deliberate: A is a
  # declaration, B is an inference, and B remedy (down --force + up) discards
  # whatever was mid-turn. Heartbeats are voluntary bookkeeping, not liveness.
  hl_require_herdr || exit 1
  local dry=0 include_stale=0 stale_mins=90 l pane ack found=0 stale_found=0 unknown_found=0 hb_unknown=0
  local has_ack probe_only hb_status hb_kind hb_age hb_ts hb_detail last_commit_epoch last_commit_age action_pane
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) dry=1 ;;
      --include-stale) include_stale=1 ;;
      --stale-mins) shift; [[ "${1:-}" =~ ^[1-9][0-9]*$ ]] || die "usage: reap [--dry-run] [--include-stale] [--stale-mins N]"; stale_mins="$1" ;;
      --stale-mins=*) stale_mins="${1#*=}"; [[ "$stale_mins" =~ ^[1-9][0-9]*$ ]] || die "bad --stale-mins" ;;
      *) die "usage: reap [--dry-run] [--include-stale] [--stale-mins N]" ;;
    esac
    shift
  done
  for l in $HL_ALL_LOOPS; do
    ack="$HL_CACHE/$l/SAFE_STOP"
    has_ack=0; [[ -f "$ack" ]] && has_ack=1
    probe_only=0; if [[ $dry -eq 1 || $has_ack -eq 0 ]]; then probe_only=1; fi
    if [[ $probe_only -eq 1 ]]; then pane="$(tracked_pane_probe "$l")"; else pane="$(tracked_pane "$l")"; fi
    [[ -n "$pane" ]] || continue          # acked and already closed — nothing to reap

    if [[ $has_ack -eq 0 ]]; then         # SIGNATURE B territory
      # ASK IS THE ONE LEGITIMATE SILENT LOOP. While it BLOCKS on a question it
      # takes no turns, so it writes no heartbeats — a blocked session is idle
      # by design. Force-closing it would destroy the pending question it exists
      # to hold. Gate on the queue: questions pending -> report, NEVER act.
      if [[ "$l" == "ask" ]] && { [[ ! -r "$HL_ASK_QUEUE" ]] || [[ -n "$(find "$HL_ASK_QUEUE" -maxdepth 1 -type f -name '*.json' 2>/dev/null | head -n 1)" ]]; }; then
        unknown_found=1
        echo "HEARTBEAT-BLOCKED? ask pane=$pane — questions pending or queue unreadable; a BLOCKED ask is silent BY DESIGN, never force it"
        continue
      fi
      hb_status="$(heartbeat_silence_minutes "$l" || true)"
      IFS='|' read -r hb_kind hb_age hb_ts hb_detail <<< "$hb_status"
      if [[ "$hb_kind" == "unknown" ]] || [[ ! "$hb_age" =~ ^-?[0-9]+$ ]]; then
        unknown_found=1; hb_unknown=1
        echo "HEARTBEAT-UNKNOWN $l pane=$pane${hb_ts:+ ts=$hb_ts} (no ack) — ${hb_detail:-unknown heartbeat state}"
        continue
      fi
      if (( hb_age > stale_mins )); then
        # Heartbeats can be skipped by a live loop, but telemetry commits cannot
        # be faked. A recent loop-branch commit corroborates liveness, so record
        # the lag and keep it off the force-close path.
        last_commit_epoch=""; last_commit_age=""
        if hl_is_code_loop "$l"; then
          last_commit_epoch="$(git -C "$(hl_worktree_path "$l")" log -1 --format=%ct "$(hl_loop_branch "$l")" 2>/dev/null || true)"
          if [[ "$last_commit_epoch" =~ ^[0-9]+$ ]]; then
            last_commit_age=$(( $(date +%s) - last_commit_epoch ))
            if (( last_commit_age <= stale_mins * 60 )); then
              echo "HEARTBEAT-LAGGING $l pane=$pane silent=${hb_age}min last-telemetry-commit=$(( last_commit_age / 60 ))min — telemetry is fresh; report only"
              continue
            fi
          fi
        fi
        stale_found=1
        if [[ $dry -eq 1 ]]; then
          echo "STALE-HEARTBEAT $l pane=$pane silent=${hb_age}min (no ack) — dry-run: would down --force $l && up"
        elif [[ $include_stale -eq 1 ]]; then
          action_pane="$(tracked_pane "$l")"
          if [[ -z "$action_pane" || "$action_pane" != "$pane" ]]; then
            echo "STALE-HEARTBEAT $l pane=$pane — pane changed; skipped force"; continue
          fi
          echo "STALE-HEARTBEAT $l pane=$pane silent=${hb_age}min — forcing: down --force $l && up"
          cmd_down --force "$l"; sleep 1; launch_loop "$l"
        else
          echo "STALE-HEARTBEAT $l pane=$pane silent=${hb_age}min (no ack) — needs: down --force $l && up"
        fi
      fi
      continue
    fi

    found=1
    if [[ $dry -eq 1 ]]; then
      echo "would reap $l (ack present, pane $pane still alive)"
    else
      echo "reaping $l — parked with an ack while pane $pane is alive"
      cmd_rotate "$l"
    fi
  done
  if [[ $found -eq 0 && $stale_found -eq 0 && $unknown_found -eq 0 ]]; then
    echo "no parked loops; no stale heartbeat suspects"
  elif [[ $found -eq 0 ]]; then
    echo "no parked loops"
  fi
  if [[ $hb_unknown -eq 1 ]]; then return 3; fi
  if [[ $stale_found -eq 1 && ( $include_stale -eq 0 || $dry -eq 1 ) ]]; then return 2; fi
  return 0
}

# ------------------------------------------------------------------ ask on demand
# ASK is spawned only when it has enough to justify a session, and torn down the
# moment it is finished. A permanent session polling an almost-always-empty
# directory costs a full context for nothing.
ask_queue_state() { # -> "<depth> <hard>"
  python3 - "$HL_ASK_QUEUE" <<'PY'
import json, os, sys
d = sys.argv[1]; depth = 0; hard = 0
if os.path.isdir(d):
    for f in os.listdir(d):
        if not f.endswith(".json"):
            continue
        # Only WELL-FORMED items count. depth drives the spawn decision, so a
        # stray .json here (an editor backup) must not be able to spawn a session.
        try:
            it = json.load(open(os.path.join(d, f)))
        except Exception:
            continue
        if not isinstance(it, dict) or not it.get("id") or not it.get("question"):
            continue
        depth += 1
        if it.get("hard_blocker"):
            hard = 1
print(depth, hard)
PY
}

cmd_ask() { # ask [--force] — spawn ASK if warranted; reap it when DONE
  hl_require_herdr || exit 1
  local force=0; [[ "${1:-}" == "--force" ]] && force=1
  local pane depth hard st
  pane="$(tracked_pane ask)"
  st="$(ask_queue_state)"; depth="${st% *}"; hard="${st#* }"

  if [[ -n "$pane" ]]; then
    if [[ -f "$HL_CACHE/ask/DONE" ]]; then
      echo "ask: DONE marker present — queue drained, tearing the session down"
      rm -f "$HL_CACHE/ask/DONE"
      cmd_down --force ask
    else
      echo "ask: running in $pane (queue depth $depth) — leaving it"
    fi
    return 0
  fi

  if (( force )) || (( hard )) || (( depth >= HL_ASK_SPAWN_THRESHOLD )); then
    local why="queue depth $depth >= $HL_ASK_SPAWN_THRESHOLD"
    (( hard )) && why="a HARD BLOCKER is queued (depth $depth)"
    (( force )) && why="--force"
    echo "ask: spawning ($why)"
    rm -f "$HL_CACHE/ask/DONE"
    launch_loop ask
  else
    echo "ask: not spawning (queue depth $depth, no hard blocker, threshold $HL_ASK_SPAWN_THRESHOLD)"
  fi
}

usage() {
  cat <<EOF
launch.sh — herd-loop fleet mechanics (run inside herdr, from any session)

  launch.sh up [loop...]        deploy loops into labeled tabs (default: $HL_DEFAULT_LOOPS)
                                idempotent — running loops are skipped. Each code
                                loop also gets a <LOOP>-CREW tab for its vendor panes
  launch.sh status              per-loop RUNNING/not, last heartbeat, queue depths
  launch.sh down [--force] [loop...]
                                graceful close: relays WIND DOWN and waits for each
                                loop SAFE_STOP ack (no ack -> the loop stays running);
                                --force skips the handshake (wedged panes only).
                                State under $HL_CACHE survives
  launch.sh rotate <loop>       fresh pane for one loop (context rotation)
  launch.sh reap [--dry-run] [--include-stale] [--stale-mins N]
                                rotate loops that PARKED themselves (ack present while
                                the pane is alive — 'status' calls those RUNNING while
                                their queue is frozen). ALSO reports wedges: a live pane
                                with no ack whose heartbeat is older than N minutes
                                (default 90). That signature is REPORT-ONLY unless
                                --include-stale, because its remedy force-closes
                                whatever was mid-turn.
                                Exit: 0 clean · 2 stale found, not acted on · 3 unknown
  launch.sh ask [--force]       spawn ASK only if the queue has >= $HL_ASK_SPAWN_THRESHOLD questions or a
                                hard blocker; reap it once it touches its DONE marker.
                                Run this EVERY CNC tick — a no-op when unwarranted
  launch.sh adopt <loop> <pane> track an already-running session as a loop
EOF
}

cmd="${1:-}"; shift || true
case "$cmd" in
  up)     cmd_up "$@" ;;
  status) cmd_status "$@" ;;
  down)   cmd_down "$@" ;;
  rotate) cmd_rotate "$@" ;;
  reap)   cmd_reap "$@" ;;
  adopt)  cmd_adopt "$@" ;;
  ask)    cmd_ask "$@" ;;
  *) usage; exit 1 ;;
esac
