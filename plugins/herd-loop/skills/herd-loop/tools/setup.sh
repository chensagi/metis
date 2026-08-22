#!/usr/bin/env bash
# setup.sh — the SETUP PHASE. Turns an arbitrary repo into one this fleet can run.
#
# WHY A SETUP PHASE EXISTS: the fleet this was ported from had every project fact
# welded into eleven scripts — the test trio, the branch names, the cache path,
# the vendor list, the device. None of that is knowable for a new repo, and
# asking a human to hand-write a config file they have never seen is how a tool
# gets abandoned at step one. So setup DETECTS what it can (package manager,
# check commands, default branch, framework, which vendor CLIs are installed),
# proposes it, and only then writes.
#
# It is also the honesty gate. `doctor` refuses to call a project ready when
# something the fleet depends on is missing, because "ready" is an assertion and
# an unverifiable requirement cannot be asserted. Three loops running unattended
# against a broken gate is exactly the failure this prevents.
#
#   setup.sh detect              print what it found (read-only, writes nothing)
#   setup.sh init [--force]      write .claude/herd-loop.json from detection
#   setup.sh labels [--dry-run]  create the queue labels on the GitHub repo
#   setup.sh doctor              preflight every dependency; exit 2 if not ready
#   setup.sh exporter            install the Claude usage meter (statusline tee)
#
# Exit: 0 ok · 1 usage/runtime · 2 not ready (doctor) or config already exists.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ROOT="${HERD_LOOP_REPO:-$(git rev-parse --show-toplevel 2>/dev/null || true)}"
CONFIG="${HERD_LOOP_CONFIG:-${ROOT:-.}/.claude/herd-loop.json}"

die() { echo "setup: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
setup.sh — prepare a repo for the herd-loop fleet

  setup.sh detect             print detected project facts (read-only)
  setup.sh init [--force]     write .claude/herd-loop.json (--force overwrites)
  setup.sh labels [--dry-run] create the queue labels on the GitHub repo
  setup.sh doctor             preflight report; exit 2 when not ready
  setup.sh exporter           install the Claude usage meter

Run in this order: detect -> init -> labels -> exporter -> doctor.
EOF
}

# ------------------------------------------------------------------ detection
# All of it in one python pass so the result is a single JSON object every other
# subcommand can consume without re-deriving anything.
detect_json() {
  ROOT_PATH="$ROOT" python3 <<'PY'
import json, os, re, subprocess, sys

root = os.environ["ROOT_PATH"]

def read(*parts):
    try:
        with open(os.path.join(root, *parts)) as fh:
            return fh.read()
    except Exception:
        return ""

def exists(*parts):
    return os.path.exists(os.path.join(root, *parts))

def sh(cmd):
    try:
        out = subprocess.run(cmd, cwd=root, capture_output=True, text=True, timeout=15)
        return out.stdout.strip() if out.returncode == 0 else ""
    except Exception:
        return ""

found = {"root": root}

# --- the MAIN checkout, which may not be where we are standing --------------
# Detection can legitimately run from inside a git worktree (someone trying the
# plugin out on a branch). `dirname(root)` would then propose a worktree root
# nested INSIDE the repo — and a nested worktree gets picked up by the test
# runner, the linter and every recursive glob, which is the exact failure the
# sibling-worktree rule exists to prevent. Resolve the real checkout instead:
# --git-common-dir points at the MAIN .git for any worktree.
common = sh(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"])
main_checkout = os.path.dirname(common) if common.endswith(".git") else root
if not main_checkout or not os.path.isdir(main_checkout):
    main_checkout = root
found["mainCheckout"] = main_checkout
found["isWorktree"] = os.path.realpath(main_checkout) != os.path.realpath(root)

# --- default branch -------------------------------------------------------
# Ask the remote first: a local HEAD can point at whatever was cloned, and the
# fleet cuts every task branch from the real default.
branch = sh(["git", "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"])
branch = branch.split("/", 1)[1] if "/" in branch else ""
if not branch:
    branch = sh(["gh", "repo", "view", "--json", "defaultBranchRef",
                 "--jq", ".defaultBranchRef.name"])
if not branch:
    branch = sh(["git", "rev-parse", "--abbrev-ref", "HEAD"]) or "main"
found["defaultBranch"] = branch

# --- ecosystem + check commands ------------------------------------------
# The check list is the local gate a PR must pass before the fleet submits it.
# Detected from what the project ALREADY defines, never invented: a check the
# repo does not have is a check that will fail on first run and stall the fleet.
checks, install, ecosystem = [], "", "unknown"
pkg_raw = read("package.json")
if pkg_raw:
    ecosystem = "node"
    try:
        pkg = json.loads(pkg_raw)
    except Exception:
        pkg = {}
    scripts = pkg.get("scripts") or {}
    deps = dict(pkg.get("dependencies") or {}, **(pkg.get("devDependencies") or {}))

    if exists("pnpm-lock.yaml"):
        runner, install = "pnpm", "pnpm install --frozen-lockfile --ignore-scripts"
    elif exists("yarn.lock"):
        runner, install = "yarn", "yarn install --frozen-lockfile --ignore-scripts"
    elif exists("bun.lockb") or exists("bun.lock"):
        runner, install = "bun", "bun install --frozen-lockfile"
    else:
        runner, install = "npm", "npm ci --ignore-scripts"
    found["packageManager"] = runner
    run = (runner + " run ") if runner != "npm" else "npm run "

    # Preference order matters: a typecheck is the cheapest real signal, so it
    # runs first and a broken build fails fast instead of after the test suite.
    for key, label in (("typecheck", "typecheck"), ("tsc", "typecheck"),
                       ("lint", "lint"), ("test", "test"), ("check", "check")):
        if key in scripts and label not in [c["name"] for c in checks]:
            checks.append({"name": label, "run": run + key})
    if not checks and "tsconfig.json" in os.listdir(root):
        checks.append({"name": "typecheck", "run": "npx tsc --noEmit"})

    # A web framework means the REVIEW loop can actually LOOK at the change
    # instead of only reading the diff. Playwright is how it looks.
    web = {"next": 3000, "vite": 5173, "react-scripts": 3000, "remix": 3000,
           "astro": 4321, "@sveltejs/kit": 5173, "nuxt": 3000}
    for dep, port in web.items():
        if dep in deps:
            found["web"] = {"framework": dep, "port": port,
                            "startCommand": run + ("dev" if "dev" in scripts else "start")}
            break
elif exists("Cargo.toml"):
    ecosystem = "rust"
    checks = [{"name": "typecheck", "run": "cargo check"},
              {"name": "lint", "run": "cargo clippy -- -D warnings"},
              {"name": "test", "run": "cargo test"}]
elif exists("go.mod"):
    ecosystem = "go"
    checks = [{"name": "build", "run": "go build ./..."},
              {"name": "vet", "run": "go vet ./..."},
              {"name": "test", "run": "go test ./..."}]
elif exists("pyproject.toml") or exists("setup.py"):
    ecosystem = "python"
    py = read("pyproject.toml")
    if "ruff" in py:
        checks.append({"name": "lint", "run": "ruff check ."})
    if "mypy" in py:
        checks.append({"name": "typecheck", "run": "mypy ."})
    checks.append({"name": "test", "run": "pytest -q"})

# A Makefile wins when it defines the same targets: it is the project's own
# stated entry point, and CI almost always calls it rather than the raw tool.
mk = read("Makefile")
if mk:
    targets = set(re.findall(r"^([a-zA-Z][\w-]*):", mk, re.M))
    for name in ("typecheck", "lint", "test", "check"):
        if name in targets:
            checks = [c for c in checks if c["name"] != name]
            checks.append({"name": name, "run": "make " + name})
    order = {"typecheck": 0, "lint": 1, "check": 2, "test": 3, "build": 0, "vet": 1}
    checks.sort(key=lambda c: order.get(c["name"], 9))

found["ecosystem"] = ecosystem
found["checks"] = checks
found["install"] = install

# --- where the fleet reads work from -------------------------------------
# Probe in convention order and fall back to a directory this plugin owns.
# `.metis/tasks` is probed last and only as a LEGACY path: it belonged to a
# plugin that no longer exists, so it may still be present in an old repo but
# nothing creates it any more.
for candidate in ("docs/specs", "specs", "docs/roadmap", ".metis/tasks"):
    if exists(candidate):
        found["specDir"] = candidate
        break
found.setdefault("specDir", "docs/specs")

# --- vendor CLIs actually installed on this machine -----------------------
# Only offer what exists. A configured vendor that is not on PATH is a lane the
# fleet will try to route to and fail, and it fails at dispatch time inside a
# loop where nobody is watching.
def which(name):
    for d in os.environ.get("PATH", "").split(os.pathsep):
        p = os.path.join(d, name)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return True
    return False

found["vendors"] = [v for v in ("codex", "grok", "agy", "gemini", "aider", "cursor-agent") if which(v)]

# --- host tooling ---------------------------------------------------------
found["tools"] = {
    "herdr": which("herdr"),
    "gh": which("gh"),
    "git": which("git"),
    "python3": which("python3"),
    "npx": which("npx"),
}
found["ghAuth"] = bool(sh(["gh", "auth", "status"]) or sh(["gh", "api", "user", "--jq", ".login"]))
remote = sh(["git", "remote", "get-url", "origin"])
found["remote"] = remote

# The project slug names the cache dir, the worktrees and the loop branches, so
# it must be stable across checkouts. The remote repo name is that; a directory
# basename is not (a worktree, or a clone into a differently named folder, would
# silently produce a second identity with its own state).
project = ""
if remote:
    # No str.removesuffix here: it is 3.9+, and this has to run on whatever
    # python3 the machine happens to ship.
    project = os.path.basename(remote.rstrip("/"))
    if project.endswith(".git"):
        project = project[:-4]
found["project"] = project or os.path.basename(main_checkout)

# Siblings of the MAIN checkout, never of a worktree we happen to be inside.
found["worktreeRoot"] = os.path.dirname(main_checkout)

print(json.dumps(found, indent=2))
PY
}

cmd_detect() {
  [[ -n "$ROOT" ]] || die "not inside a git repository"
  detect_json
}

# ------------------------------------------------------------------ init
cmd_init() {
  [[ -n "$ROOT" ]] || die "not inside a git repository"
  local force=0
  [[ "${1:-}" == "--force" ]] && force=1
  if [[ -f "$CONFIG" && $force -eq 0 ]]; then
    echo "setup: $CONFIG already exists (use --force to overwrite)" >&2
    return 2
  fi

  local detected; detected="$(detect_json)" || die "detection failed"

  mkdir -p "$(dirname "$CONFIG")"
  DETECTED="$detected" OUT="$CONFIG" python3 <<'PY'
import json, os

d = json.loads(os.environ["DETECTED"])
out = os.environ["OUT"]

cfg = {
    "project": d["project"],
    "defaultBranch": d["defaultBranch"],
    "worktreeRoot": d["worktreeRoot"],
    "telemetryDir": ".herd-loop/telemetry",
    "specDir": d["specDir"],
    "loops": {
        # Cost tiering per the Metis hierarchy: the cheapest model that can do
        # the job. WRITER orchestrates vendors and rarely needs to reason hard;
        # REVIEW and SHIP hold the two gates worth paying for; ASK only relays.
        "writer": {"enabled": True, "model": "sonnet", "effort": "high"},
        "review": {"enabled": True, "model": "opus", "effort": "high"},
        "ship":   {"enabled": True, "model": "opus", "effort": "high"},
        "ask":    {"enabled": True, "model": "sonnet", "effort": "medium"},
    },
    "checks": {
        "install": d.get("install") or "",
        "commands": d.get("checks") or [],
    },
    "labels": {
        "queue": "queue:review",
        "pass": "review:pass",
        "fail": "review:fail",
        "build": "loop:build",
        "claim": "claimed:ship",
        "hold": "hold",
        "human": "human-required",
        "finding": "finding",
    },
    "vendors": d.get("vendors") or [],
    "budget": {
        "fiveHourPausePct": 25,
        "weeklyHaltAbsPct": 75,
        "weeklyEnvelopePts": 25,
        "vendorTapFiveHourPct": 25,
        "vendorTapWeeklyPct": 75,
        "ciUsedMaxPct": 75,
        "ciIncludedMinutes": 2000,
        "contextRotateK": 400,
    },
    "cnc": {"intervalMin": 30, "auditEvery": 3, "askSpawnThreshold": 5},
}

web = d.get("web")
if web:
    # Detected a web framework, so give REVIEW eyes on the change. Playwright
    # drives a real browser, which is the difference between reviewing a diff
    # and reviewing what the user will actually see.
    cfg["loops"]["review"]["browser"] = {
        "enabled": True,
        "baseUrl": "http://localhost:%d" % web["port"],
        "startCommand": web["startCommand"],
    }

with open(out, "w") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
print("wrote " + out)
PY

  echo
  echo "Review it, then run:"
  echo "  bash $HERE/setup.sh labels     # create the queue labels"
  echo "  bash $HERE/setup.sh exporter   # install the Claude usage meter"
  echo "  bash $HERE/setup.sh doctor     # confirm the fleet can actually start"
}

# ------------------------------------------------------------------ labels
# The label queue IS the coordination substrate — a PR moves between loops by
# changing labels and nothing else. Missing labels do not error loudly; they
# make `gh pr list --label` return empty forever, so the fleet looks idle while
# work piles up. Hence a dedicated, idempotent creation step.
cmd_labels() {
  local dry=0
  [[ "${1:-}" == "--dry-run" ]] && dry=1
  . "$HERE/config.sh"
  command -v gh >/dev/null || die "gh CLI not on PATH"

  _label() { # _label <name> <color> <description>
    if (( dry )); then
      echo "would ensure label: $1 ($3)"
      return 0
    fi
    if gh label create "$1" --color "$2" --description "$3" >/dev/null 2>&1; then
      echo "created  $1"
    elif gh label edit "$1" --color "$2" --description "$3" >/dev/null 2>&1; then
      echo "exists   $1"
    else
      echo "FAILED   $1 — check gh auth and repo write access" >&2
      return 1
    fi
  }

  local rc=0
  _label "$HL_LABEL_QUEUE"   "0E8A16" "Ready for the REVIEW loop to gate" || rc=1
  _label "$HL_LABEL_PASS"    "1D76DB" "REVIEW passed it; SHIP may merge" || rc=1
  _label "$HL_LABEL_FAIL"    "D93F0B" "REVIEW found problems; WRITER fixes and re-queues" || rc=1
  _label "$HL_LABEL_BUILD"   "5319E7" "A scoped work order for the WRITER loop" || rc=1
  _label "$HL_LABEL_CLAIM"   "FBCA04" "SHIP has claimed this PR for a merge transaction" || rc=1
  _label "$HL_LABEL_HOLD"    "BFDADC" "Do not let the fleet touch this" || rc=1
  _label "$HL_LABEL_HUMAN"   "B60205" "Needs a decision only a human can make" || rc=1
  _label "$HL_LABEL_FINDING" "D4C5F9" "A problem the fleet found while exercising the project" || rc=1
  return $rc
}

# ------------------------------------------------------------------ exporter
cmd_exporter() { . "$HERE/config.sh"; bash "$HERE/usage.sh" install-exporter; }

# ------------------------------------------------------------------ doctor
# FAILS CLOSED. Anything it cannot verify is reported as not-ready rather than
# assumed fine: the whole point of the gate is that three unattended sessions do
# not start against a dependency nobody checked.
cmd_doctor() {
  local problems=0 warnings=0
  ok()   { echo "  ok       $*"; }
  bad()  { echo "  MISSING  $*"; problems=$((problems+1)); }
  warn() { echo "  warn     $*"; warnings=$((warnings+1)); }

  echo "herd-loop doctor"
  echo
  echo "host:"
  command -v git    >/dev/null && ok "git" || bad "git"
  command -v python3 >/dev/null && ok "python3" || bad "python3 (every tool parses JSON with it)"
  command -v gh     >/dev/null && ok "gh CLI" || bad "gh CLI — the queue lives on GitHub PR labels"
  if command -v gh >/dev/null; then
    if gh auth status >/dev/null 2>&1; then ok "gh authenticated"; else bad "gh not authenticated (gh auth login)"; fi
  fi
  if command -v herdr >/dev/null; then ok "herdr CLI"; else bad "herdr CLI — the fleet runs as herdr tabs"; fi
  if [[ "${HERDR_ENV:-}" == "1" ]]; then ok "running inside herdr"; else warn "not inside herdr right now (HERDR_ENV != 1) — 'up' will refuse until you are"; fi

  echo
  echo "project:"
  if [[ -z "$ROOT" ]]; then bad "not inside a git repository"; echo; echo "NOT READY"; return 2; fi
  ok "git repo at $ROOT"
  if [[ -f "$CONFIG" ]]; then ok "config $CONFIG"; else bad "config missing — run: setup.sh init"; echo; echo "NOT READY"; return 2; fi

  . "$HERE/config.sh" || { echo; echo "NOT READY (config unreadable)"; return 2; }
  ok "project=$HL_PROJECT  branch=$HL_DEFAULT_BRANCH  loops=[$HL_DEFAULT_LOOPS]"

  if git -C "$ROOT" show-ref --verify --quiet "refs/remotes/origin/$HL_DEFAULT_BRANCH"; then
    ok "origin/$HL_DEFAULT_BRANCH exists"
  else
    bad "origin/$HL_DEFAULT_BRANCH not found — loops cut every branch from it"
  fi

  if [[ -w "$HL_WORKTREE_ROOT" ]]; then ok "worktree root writable: $HL_WORKTREE_ROOT"
  else bad "worktree root not writable: $HL_WORKTREE_ROOT"; fi

  echo
  echo "checks (the gate a PR must pass before the fleet submits it):"
  if [[ -z "$HL_CHECK_RUNS" ]]; then
    bad "no check commands configured — WRITER would submit unverified PRs and REVIEW would have nothing to run"
  else
    _show() { echo "  ok       $1"; }
    hl_each_check _show
  fi

  echo
  echo "labels:"
  if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
    local existing missing=""
    existing="$(gh label list --limit 200 --json name --jq '.[].name' 2>/dev/null || true)"
    if [[ -z "$existing" ]]; then
      warn "could not list labels (no repo write access, or no GitHub remote)"
    else
      local l
      for l in "$HL_LABEL_QUEUE" "$HL_LABEL_PASS" "$HL_LABEL_FAIL" "$HL_LABEL_BUILD" "$HL_LABEL_CLAIM"; do
        grep -qx "$l" <<<"$existing" || missing="${missing:+$missing }$l"
      done
      if [[ -n "$missing" ]]; then bad "labels not created: $missing (run: setup.sh labels)"; else ok "queue labels present"; fi
    fi
  else
    warn "skipped (gh unavailable)"
  fi

  echo
  echo "cost governor:"
  if [[ -f "$HL_METER" ]] || [[ -n "$(find "$HL_SESSIONS_DIR" -maxdepth 1 -name '*.json' 2>/dev/null | head -1)" ]]; then
    ok "Claude usage meter present ($HL_METER)"
  else
    bad "no Claude usage meter — the fleet would run with NO budget brake (run: setup.sh exporter, then keep one Claude session live)"
  fi

  echo
  echo "vendors (each runs on its OWN quota; every task routed to one spares the shared Claude pool):"
  if [[ -z "$HL_VENDORS" ]]; then
    warn "none configured — all delegation falls back to Claude subagents on the shared budget"
  else
    local v
    for v in $HL_VENDORS; do
      if command -v "$v" >/dev/null; then ok "$v"; else bad "$v configured but not on PATH"; fi
    done
  fi

  if [[ "$HL_REVIEW_BROWSER" == "1" ]]; then
    echo
    echo "review browser lane (Playwright):"
    [[ -n "$HL_REVIEW_BROWSER_URL" ]] && ok "base URL $HL_REVIEW_BROWSER_URL" || bad "browser lane enabled but no baseUrl"
    [[ -n "$HL_REVIEW_BROWSER_START" ]] && ok "start command: $HL_REVIEW_BROWSER_START" || warn "no startCommand — REVIEW cannot bring the app up itself"
    warn "Playwright MCP must be available to the REVIEW session (mcp__plugin_playwright_playwright__*)"
  fi

  echo
  if (( problems )); then
    echo "NOT READY — $problems blocking, $warnings warning(s)"
    return 2
  fi
  echo "READY — $warnings warning(s). Start with: bash $HERE/launch.sh up"
  return 0
}

case "${1:-}" in
  detect)   shift; cmd_detect "$@" ;;
  init)     shift; cmd_init "$@" ;;
  labels)   shift; cmd_labels "$@" ;;
  exporter) shift; cmd_exporter "$@" ;;
  doctor)   shift; cmd_doctor "$@" ;;
  ""|-h|--help|help) usage ;;
  *) usage; exit 1 ;;
esac
