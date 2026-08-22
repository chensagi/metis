#!/usr/bin/env bash
# config.sh — the ONE place every herd-loop tool reads project configuration.
#
# WHY THIS EXISTS: the system this was ported from hardcoded a single project
# everywhere — one cache path, one worktree naming scheme, one test trio, one
# vendor trio, one simulator. Every tool knew the project by name. Generalizing
# meant giving all of them a single loader instead of parameterizing each one,
# because a config read in eleven places drifts in eleven directions.
#
# Everything is derived from ONE file: <repo>/.claude/herd-loop.json (override
# with $HERD_LOOP_CONFIG). Run `setup.sh` to generate it — it detects most of
# this from the repo.
#
# Usage from another tool:
#   HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   . "$HERE/config.sh"          # loads config, exports HL_*, dies if missing
#   . "$HERE/config.sh" --soft   # same but returns 1 instead of dying
#
# macOS system bash 3.2 safe: no associative arrays, no mapfile.
# shellcheck shell=bash

HL_SOFT=0
[[ "${1:-}" == "--soft" ]] && HL_SOFT=1

hl_die() { echo "herd-loop: $*" >&2; if (( HL_SOFT )); then return 1; else exit 1; fi; }

# ---------------------------------------------------------------- locate things
HL_TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HL_SKILL_DIR="$(cd "$HL_TOOLS_DIR/.." && pwd)"

# The repo is resolved from the CWD, never from this script location. The skill
# lives in a plugin directory outside the project, and a loop runs from its own
# worktree — so location-based resolution would point every loop at the plugin
# checkout instead of at the code it is supposed to be working on.
HL_ROOT="${HERD_LOOP_REPO:-$(git rev-parse --show-toplevel 2>/dev/null || true)}"
[[ -n "$HL_ROOT" ]] || hl_die "not inside a git repository (cd to your project first)" || return 1

HL_CONFIG="${HERD_LOOP_CONFIG:-$HL_ROOT/.claude/herd-loop.json}"

hl_config_exists() { [[ -f "$HL_CONFIG" ]]; }

if ! hl_config_exists; then
  hl_die "no config at $HL_CONFIG — run: bash $HL_TOOLS_DIR/setup.sh init" || return 1
fi

# ---------------------------------------------------------------- parse it once
# python3 emits shell-quoted assignments; bash evals them. Defaults live HERE, in
# the emitter, so a partial config (the common case after a hand edit) still
# produces a complete environment instead of empty strings that fail obscurely
# three tools later.
#
# NB: no apostrophes anywhere inside the quoted heredoc below, comments included.
# It is nested in a command substitution, where bash can mis-parse a lone
# apostrophe as an unterminated quote.
_hl_env="$(HL_CONFIG_PATH="$HL_CONFIG" HL_ROOT_PATH="$HL_ROOT" python3 <<'PY'
import json, os, shlex, sys

path = os.environ["HL_CONFIG_PATH"]
root = os.environ["HL_ROOT_PATH"]
try:
    with open(path) as fh:
        cfg = json.load(fh)
except Exception as exc:
    sys.stderr.write("herd-loop: cannot parse %s: %s\n" % (path, exc))
    sys.exit(1)
if not isinstance(cfg, dict):
    sys.stderr.write("herd-loop: %s must contain a JSON object\n" % path)
    sys.exit(1)

out = []
def put(key, value):
    out.append("%s=%s" % (key, shlex.quote(str(value))))

def expand(p):
    return os.path.expanduser(os.path.expandvars(str(p)))

# --- identity -------------------------------------------------------------
project = str(cfg.get("project") or os.path.basename(root)).strip()
# The project slug becomes a path segment and a branch suffix, so anything that
# is not a safe identifier is folded away rather than trusted.
slug = "".join(ch if (ch.isalnum() or ch in "-_") else "-" for ch in project).strip("-") or "project"
put("HL_PROJECT", slug)
put("HL_DEFAULT_BRANCH", cfg.get("defaultBranch") or "main")

# --- filesystem layout ----------------------------------------------------
# Worktrees are SIBLINGS of the main checkout by default, never nested inside
# it: a nested worktree gets picked up by the project test runner, the linter
# and any recursive glob, which is how a fleet ends up typechecking itself.
put("HL_WORKTREE_ROOT", expand(cfg.get("worktreeRoot") or os.path.dirname(root)))
put("HL_CACHE", expand(cfg.get("cacheDir") or ("~/.cache/herd-loop/" + slug)))
put("HL_TELEMETRY_DIR", cfg.get("telemetryDir") or ".herd-loop/telemetry")
put("HL_SPEC_DIR", cfg.get("specDir") or ".metis/tasks")
# Optional: a repo-relative file injected into every loop boot prompt. Loops
# make hundreds of small judgment calls nobody reviews individually, and a
# shared north star is the cheapest way to keep those calls pointing one way.
vision = cfg.get("visionFile")
if vision is None:
    for candidate in ("docs/VISION.md", "VISION.md", ".metis/VISION.md"):
        if os.path.exists(os.path.join(root, candidate)):
            vision = candidate
            break
put("HL_VISION_FILE", vision or "")

# --- loops ----------------------------------------------------------------
loops = cfg.get("loops") or {}
if not isinstance(loops, dict):
    loops = {}
# Order is fixed, not read from the config: it is the pipeline order, and a
# launcher that starts SHIP before WRITER is not a preference, it is a bug.
known = ["writer", "review", "ship", "ask"]
enabled = [n for n in known if loops.get(n, {}).get("enabled", True)]
put("HL_ALL_LOOPS", " ".join(known))
# ASK is deliberately NOT in the default set. It is an on-demand channel that
# the CNC spawns when questions pile up, not a session that idles on an empty
# directory around the clock.
put("HL_DEFAULT_LOOPS", " ".join(n for n in enabled if n != "ask"))
# ASK has no worktree, no branch and no telemetry: it only drains a queue.
put("HL_CODE_LOOPS", " ".join(n for n in enabled if n != "ask"))

# Cost tiering follows the Metis hierarchy: the cheapest model that can do the
# job. WRITER orchestrates vendors so it does not need the strong model; REVIEW
# and SHIP make the judgment calls (gate, merge) that are worth paying for; ASK
# only relays.
tier_default = {
    "writer": ("sonnet", "high"),
    "review": ("opus", "high"),
    "ship":   ("opus", "high"),
    "ask":    ("sonnet", "medium"),
}
for name in known:
    spec = loops.get(name) or {}
    model, effort = tier_default[name]
    put("HL_MODEL_" + name.upper(), spec.get("model") or model)
    put("HL_EFFORT_" + name.upper(), spec.get("effort") or effort)

# --- checks (the local gate every PR must pass before it is submitted) -----
checks = cfg.get("checks") or {}
put("HL_INSTALL_CMD", checks.get("install") or "")
cmds = checks.get("commands") or []
names, runs = [], []
for entry in cmds:
    if isinstance(entry, str):
        names.append("check"); runs.append(entry)
    elif isinstance(entry, dict) and entry.get("run"):
        names.append(str(entry.get("name") or "check")); runs.append(str(entry["run"]))
put("HL_CHECK_NAMES", " ".join(names))
# Commands contain spaces, so they cannot ride in a space-joined string. A
# newline-delimited blob keeps them intact under bash 3.2 without arrays.
put("HL_CHECK_RUNS", "\n".join(runs))

# --- labels (the queue IS the coordination; nothing lives in a conversation) --
labels = cfg.get("labels") or {}
label_defaults = {
    "queue":   "queue:review",
    "pass":    "review:pass",
    "fail":    "review:fail",
    "build":   "loop:build",
    "claim":   "claimed:ship",
    "hold":    "hold",
    "human":   "human-required",
    "finding": "finding",
}
for key, default in label_defaults.items():
    put("HL_LABEL_" + key.upper(), labels.get(key) or default)

# --- review loop surface --------------------------------------------------
review = (loops.get("review") or {})
browser = review.get("browser") or {}
put("HL_REVIEW_BROWSER", "1" if browser.get("enabled") else "0")
put("HL_REVIEW_BROWSER_URL", browser.get("baseUrl") or "")
put("HL_REVIEW_BROWSER_START", browser.get("startCommand") or "")
put("HL_REVIEW_QA_SKILL", review.get("qaSkill") or "")

# --- vendors --------------------------------------------------------------
# Vendor CLIs run on their OWN quota. Every task routed to one is a task that
# does not spend the shared Claude pool the whole fleet lives on.
vendors = cfg.get("vendors")
if vendors is None:
    vendors = []
if isinstance(vendors, str):
    vendors = vendors.split()
names = []
for entry in vendors:
    # An entry is either a bare name (use the built-in quota-screen spec) or an
    # object overriding how to read that CLI screen. See hl_vendor_spec.
    if isinstance(entry, dict):
        if entry.get("name"):
            names.append(str(entry["name"]))
    elif entry:
        names.append(str(entry))
put("HL_VENDORS", " ".join(names))

# --- budget ---------------------------------------------------------------
budget = cfg.get("budget") or {}
put("HL_FIVEH_PAUSE_PCT", budget.get("fiveHourPausePct", 25))
put("HL_WEEKLY_HALT_ABS_PCT", budget.get("weeklyHaltAbsPct", 75))
put("HL_WEEKLY_ENVELOPE_PTS", budget.get("weeklyEnvelopePts", 25))
put("HL_VENDOR_TAP_5H_PCT", budget.get("vendorTapFiveHourPct", 25))
put("HL_VENDOR_TAP_WEEKLY_PCT", budget.get("vendorTapWeeklyPct", 75))
put("HL_CI_USED_MAX_PCT", budget.get("ciUsedMaxPct", 75))
put("HL_CI_INCLUDED_MINUTES", budget.get("ciIncludedMinutes", 2000))
put("HL_CONTEXT_ROTATE_K", budget.get("contextRotateK", 400))

# --- CNC ------------------------------------------------------------------
cnc = cfg.get("cnc") or {}
put("HL_CNC_INTERVAL_MIN", cnc.get("intervalMin", 30))
put("HL_CNC_AUDIT_EVERY", cnc.get("auditEvery", 3))
put("HL_ASK_SPAWN_THRESHOLD", cnc.get("askSpawnThreshold", 5))

print("\n".join(out))
PY
)" || { hl_die "config load failed"; return 1 2>/dev/null || exit 1; }

eval "$_hl_env"
unset _hl_env

# ---------------------------------------------------------------- derived paths
HL_PANES_FILE="$HL_CACHE/panes.tsv"          # <pane_id>\t<loop>\t<tab_id>\t<crew_tab_id>
HL_ASK_QUEUE="$HL_CACHE/ask/queue"
HL_ASK_ANSWERED="$HL_CACHE/ask/answered"
HL_PAGED_FILE="$HL_CACHE/cnc/paged.json"
HL_LEDGER="$HL_CACHE/usage-ledger.jsonl"
HL_METER="${CLAUDE_USAGE_FILE:-$HL_CACHE/claude-usage.json}"
HL_SESSIONS_DIR="${CLAUDE_SESSIONS_DIR:-$HL_CACHE/sessions}"

export HL_TOOLS_DIR HL_SKILL_DIR HL_ROOT HL_CONFIG HL_PANES_FILE \
       HL_ASK_QUEUE HL_ASK_ANSWERED HL_PAGED_FILE HL_LEDGER HL_METER HL_SESSIONS_DIR

# ---------------------------------------------------------------- helpers
# Per-loop overrides win over the config file, so an operator can A/B a model on
# one loop without editing (and later forgetting to revert) the shared file.
hl_loop_model() {
  local up; up="$(echo "$1" | tr '[:lower:]' '[:upper:]')"
  local override; eval "override=\${HERD_LOOP_${up}_MODEL:-}"
  if [[ -n "$override" ]]; then echo "$override"; else eval "echo \"\$HL_MODEL_${up}\""; fi
}

hl_loop_effort() {
  local up; up="$(echo "$1" | tr '[:lower:]' '[:upper:]')"
  local override; eval "override=\${HERD_LOOP_${up}_EFFORT:-}"
  if [[ -n "$override" ]]; then echo "$override"; else eval "echo \"\$HL_EFFORT_${up}\""; fi
}

hl_loop_label() { echo "$1" | tr '[:lower:]' '[:upper:]'; }

hl_valid_loop() { case " $HL_ALL_LOOPS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

hl_is_code_loop() { case " $HL_CODE_LOOPS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

hl_worktree_path() { echo "$HL_WORKTREE_ROOT/$HL_PROJECT-loop-$1"; }

# Each loop lives on its own long-living branch carrying ITS telemetry commits.
# Never the literal default branch — that one belongs to the operator.
hl_loop_branch() { echo "${HL_DEFAULT_BRANCH}_$1"; }

hl_require_herdr() {
  [[ "${HERDR_ENV:-}" == "1" ]] || { echo "herd-loop: not inside herdr (HERDR_ENV != 1) — open the herdr console first" >&2; return 1; }
  command -v herdr >/dev/null || { echo "herd-loop: herdr CLI not on PATH" >&2; return 1; }
}

# Iterate the configured check commands: `hl_each_check some_function`
hl_each_check() {
  local fn="$1" line
  [[ -n "$HL_CHECK_RUNS" ]] || return 0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    "$fn" "$line"
  done <<< "$HL_CHECK_RUNS"
}

hl_json_get() { python3 -c "import sys,json; d=json.load(sys.stdin); print($1)"; }

# How to read one vendor quota screen. Prints five tab-separated fields:
#   <cli> <readyPattern> <usageCommand> <metricPattern> <mode>
# mode is percent-used or percent-left, because the CLIs disagree about which
# direction their number runs and reading one as the other inverts the gate —
# a vendor at 90% spent would look 90% free.
#
# Built-in specs cover the CLIs whose screens are known; a config entry may be a
# plain name (use the built-in) or an object that overrides any field, so a new
# vendor CLI needs no code change here.
hl_vendor_spec() {
  HL_VENDOR_NAME="$1" HL_CONFIG_PATH="$HL_CONFIG" python3 <<'PY'
import json, os

name = os.environ["HL_VENDOR_NAME"]

# Read-only commands ONLY. Some CLIs bill a quota reset for the wrong verb:
# codex /usage SPENDS one, so the status screen is the correct read.
builtin = {
    "codex": ("codex", "OpenAI Codex", "/status", "Weekly limit", "percent-left"),
    "grok":  ("grok", "shortcuts|Grok", "/usage show", "Weekly limit", "percent-used"),
    "agy":   ("agy", "Antigravity CLI", "/usage", "Weekly Limit", "percent-left"),
    "gemini": ("gemini", "Gemini CLI", "/stats", "Weekly", "percent-used"),
}
spec = builtin.get(name, (name, ".", "/status", "%", "percent-used"))

try:
    with open(os.environ["HL_CONFIG_PATH"]) as fh:
        cfg = json.load(fh)
except Exception:
    cfg = {}

for entry in cfg.get("vendors") or []:
    if isinstance(entry, dict) and entry.get("name") == name:
        spec = (
            entry.get("cli") or spec[0],
            entry.get("readyPattern") or spec[1],
            entry.get("usageCommand") or spec[2],
            entry.get("metricPattern") or spec[3],
            entry.get("mode") or spec[4],
        )
        break

print("\t".join(spec))
PY
}

return 0 2>/dev/null || true
