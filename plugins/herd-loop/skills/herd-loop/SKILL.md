---
name: herd-loop
description: Run a continuous dev fleet on this repo — three long-lived Claude sessions (WRITER / REVIEW / SHIP) that pass work through GitHub label queues, plus an on-demand ASK channel, all paced by a cost governor. Use when the user says "set up the loop", "start the loops", "loop status", "bring the fleet up/down", or runs /herd-loop. Requires herdr.
allowed-tools: Bash, Read, Write, Edit, Glob, Grep, WebSearch, WebFetch, AskUserQuestion, CronCreate, CronList, CronDelete
argument-hint: "[setup|up|status|down|retro]"
---

# herd-loop — the fleet console

Three long-lived Claude Code sessions run this repo's dev cycle on demand,
passing work through **GitHub label queues**. You are the **CNC** — the watcher
that starts them, paces them against the budget, and is the only agent allowed
to interrupt a human.

**Everything is config-driven.** `.claude/herd-loop.json` in the project root
defines the loops, their models, the check commands, the labels, the vendors,
and the budget gates. `setup` writes it. Nothing in this skill is specific to
any one project.

```
human (any tab, or a phone via Remote Control)
   │ direct instructions + specs in specDir           ▲ quiet by default —
   ▼                                                  │ real blockers only
 WRITER ── PR (non-draft) ───────► [labels.queue] ──► REVIEW
   ▲   (a human's non-draft PRs                       │ review lenses +
   │    enter the same queue)                         │ checks + optional browser
   ├──◄── [labels.fail] + findings ◄──────────────────┤
   │                                                  ▼
   │                                  [labels.pass] ──► SHIP ──merge──► base
   └──◄── [labels.build] orders ◄── SHIP                      │
          (cut from specDir + triaged findings                ▼
           + the open issue backlog)        REVIEW is NEVER dark: it exercises
                                            the project whenever the queue is
                                            empty and files findings
```

**Work ladder** (a loop is idle only when EVERY rung is empty):
`labels.fail` → `labels.queue` → `labels.build` → issue backlog → findings →
the maintenance floor.

| Loop | Charter | Does |
|------|---------|------|
| WRITER | `loops/writer.md` | All writing (code/tests/docs/content). Owns each PR until it passes — fixes, rebases, re-queues. One consolidated PR per 1-5h of work. Orchestrates vendor CLIs; never merges |
| REVIEW | `loops/review.md` | The quality gate: runs `checks.commands` for real, fans out review lenses, optionally drives the app in Playwright, files `labels.pass`/`labels.fail` + findings. Never fixes, never merges. Never dark — exercises the project when the queue empties |
| SHIP | `loops/ship.md` | Light steward + **only merger**. Final gate on `labels.pass`, cuts specs and the issue backlog into work orders, triages findings, audits the fleet |
| ASK | `loops/ask.md` | **Not a standing loop.** The CNC spawns it when the queue hits `askSpawnThreshold` or a hard blocker lands, and tears it down on its `DONE` marker. It **AUTHORS** each question — reads the linked issue, rewrites it into something answerable cold, offers real forks — then blocks on `AskUserQuestion` so the CNC never has to |

**Delegation is vendor-first.** Vendor CLIs listed in `vendors` run on their own
quota; a Claude subagent burns the shared pool the whole fleet lives on. Loops
stay meter-blind: the CNC writes the verdict to
`<cacheDir>/vendor-availability.json` each tick and loops read that file. Doing
routine work in a Claude subagent while its vendor is `ok` violates the charter
— coach the loop when you see it. With no vendors configured, everything runs on
Claude subagents and the budget gates matter more, not less.

## Commands

Every tool is under `${CLAUDE_PLUGIN_ROOT}/skills/herd-loop/tools/`. Set
`T="${CLAUDE_PLUGIN_ROOT}/skills/herd-loop/tools"` once and use `$T/...` below.

```bash
# --- setup (run once per repo) ---
bash $T/setup.sh detect          # what it found: package manager, checks, branch, vendors
bash $T/setup.sh init            # write .claude/herd-loop.json (--force to overwrite)
bash $T/setup.sh labels          # create the queue labels on the GitHub repo
bash $T/setup.sh exporter        # install the Claude usage meter (statusline tee)
bash $T/setup.sh doctor          # preflight; exit 2 = not ready, with reasons

# --- fleet ---
bash $T/launch.sh up             # deploy loops into labeled tabs; idempotent
bash $T/launch.sh up writer      # partial deploy
bash $T/launch.sh status         # per-loop RUNNING/not, last heartbeat, queue depths
bash $T/launch.sh down [loop...] # SAFE_STOP handshake, then close (state survives)
bash $T/launch.sh rotate <loop>  # fresh pane for one loop (context rotation)
bash $T/launch.sh reap [--dry-run] [--include-stale]
                                 # rotate loops that parked themselves; report wedges
bash $T/launch.sh ask [--force]  # spawn ASK only when warranted; reap it when DONE
bash $T/launch.sh adopt <loop> <pane>

# --- the human channel (from ANY producer: a loop, a script, CI, you) ---
bash $T/ask.sh enqueue --from <who> --header <chip> --question <text> \
     --option "Label|What happens if chosen" [--hard-blocker] [--reply-to <pane>]
bash $T/ask.sh list | depth

# --- cost governor ---
bash $T/usage.sh governor        # the verdict; run EVERY tick and obey it
bash $T/usage.sh claude          # 5h% + weekly% + resets + meter age
bash $T/usage.sh snapshot fleet-up
bash $T/usage.sh vendor-availability   # refresh the file loops read for routing
bash $T/usage.sh vendor-priority       # rank usable vendors; name the tapped ones
bash $T/vendors.sh               # show/set which vendors are allowed (quarantine w/ TTL)

# --- merge (SHIP only) ---
bash $T/merge-pr.sh <PR#>        # atomic claim + SHA-pinned rebase-merge + cleanup
```

## When the user invokes `/herd-loop`

### `setup` (or no config exists yet) — THE SETUP PHASE

Never skip this and never guess the values. Run it as a conversation:

1. **`bash $T/setup.sh detect`** and *show the user what it found* — the default
   branch, the package manager, the check commands, the spec directory, which
   vendor CLIs are installed, whether a web framework was detected.
2. **Confirm the parts that matter before writing anything.** Use
   `AskUserQuestion` for the ones where a wrong guess costs real work:
   - **The check commands.** This is the gate every PR must pass. A command the
     project does not actually have will fail on the first run and stall the
     whole fleet; a missing one lets unverified code through the gate.
   - **The browser lane** — enable it only if a running dev server is realistic
     on this machine. When enabled, REVIEW drives `baseUrl` through Playwright
     (`mcp__plugin_playwright_playwright__*`) and looks at what actually
     changed, instead of only reading diffs.
   - **Vendors.** Only offer CLIs `detect` found on PATH. A configured vendor
     that is not installed is a lane that fails at dispatch time inside a loop
     nobody is watching.
3. **`bash $T/setup.sh init`**, then open `.claude/herd-loop.json` and apply the
   confirmed answers.
4. **`bash $T/setup.sh labels`** — the label queue IS the coordination
   substrate. Missing labels do not error: `gh pr list --label` just returns
   empty forever, so the fleet looks idle while work piles up.
5. **`bash $T/setup.sh exporter`** — installs the statusline tee that makes the
   Claude usage meter exist. **Without it there is no budget brake at all.**
6. **`bash $T/setup.sh doctor`** — it fails closed. Fix every blocking line
   before starting the fleet; report what it says rather than paraphrasing.
7. Suggest committing `.claude/herd-loop.json` — loops read it from their own
   worktrees, so an uncommitted config is invisible to every one of them.

### `up` (or no args, with a config present)

1. `bash $T/launch.sh up` — report the tab labels it printed.
2. **Arm the CNC loop.** If `CronList` already shows a job named
   `herd-loop-cnc-tick`, do NOT create another. Otherwise `CronCreate` a
   session-local recurring job **named `herd-loop-cnc-tick`** on
   `*/<cnc.intervalMin> * * * *`, whose prompt is the CNC routine below. This
   session then wakes each tick and runs it.
3. Idempotent: `up` skips running loops, and the cron name is the dedupe key.
   The cron is session-local — re-run `/herd-loop` to re-arm after closing this
   tab.

### `status`
Run `bash $T/launch.sh status`, then skim `<cacheDir>/*/state.json` for a
one-paragraph health read. Include the queue depths.

### `down`
Confirm with the user, then `bash $T/launch.sh down`. The launcher does the
graceful half itself: it relays WIND DOWN to each loop and **waits for that
loop's `SAFE_STOP` ack — no ack means that loop stays RUNNING.** Use
`down --force <loop>` only for a genuinely wedged pane, deliberately. After the
tabs close, flush telemetry: for each loop with unmerged telemetry
(`git log origin/<base>..origin/<base>_<loop> --oneline`), open a PR and merge
it. Disjoint paths make those merges clean.

### `retro`
Read `<cacheDir>/*/` and the committed `<telemetryDir>/` records — tasks,
workers, heartbeats. That record is the flight recorder; start there rather than
reconstructing the day from memory.

## The CNC routine (what each tick does)

You are a **LIGHT watcher, not a babysitter.** Quiet by default — silence means
healthy. No routine digest, no status pings.

**Every tick (a glance):**
- Bump `<cacheDir>/cnc/tick` (an integer on disk, so it survives context
  compaction).
- Queue depths (`gh pr list` by label) and loop liveness (heartbeat freshness).
- `bash $T/usage.sh governor` — **obey the verdict** (below).
- `bash $T/usage.sh vendor-availability` and `ci-availability` — refresh the
  files loops read. Both scrapes are TTL-bounded, so a tick stays cheap.
- `bash $T/launch.sh ask` — a no-op unless the queue warrants a session.
- `bash $T/launch.sh reap --dry-run` — catch a loop that parked itself.
- Append one line to `<cacheDir>/cnc/checkup-ledger.md`.

**Deep audit every `cnc.auditEvery` ticks:** read each loop's recent telemetry.
Is it **vendor-first** (`workers.jsonl` shows vendors, not all Claude)? Is it
shipping or idling? Is any loop over `budget.contextRotateK`? Deliver any stray
answers sitting in `ask/answered/` whose requester never got them.

**Rotate:** any loop over its context band, or flagged by `reap` → `bash
$T/launch.sh rotate <loop>`. A loop blocked on a call emits no heartbeats and is
never flagged — **never rotate ASK mid-question.**

**Coach a loop directly (NOT the human).** A loop stuck, not offloading to an
`ok` vendor, producing weak output, or stale >30min → send THAT loop's pane a
specific message. This is your main lever, and it is almost always the right one.

### NEVER call `AskUserQuestion` yourself while the fleet is running

It **freezes this session** — the cron cannot tick, so nothing watches the fleet
while it burns budget unattended. You have exactly two ways to reach a human,
and only one of them blocks anybody:

- **Fleet-running question → mint it into the ASK queue.** When a loop records a
  blocker in `state.json` under `awaiting_founder` that you judge genuinely
  needs a human, file it with `ask.sh enqueue` (add `--hard-blocker` if nothing
  else can proceed), then run `bash $T/launch.sh ask`, which spawns the session
  only when warranted and reaps it when drained. **You keep ticking.**
- **Stop-condition → wind down FIRST, then ask directly.** For a real stop
  (budget halt, base branch broken with no self-heal, ≥2 loops dead), run
  `bash $T/launch.sh down` first. The fleet is then stopped, so a blocking
  question from this session is safe — nothing is running to go blind.

**NOT reasons to interrupt anyone** (steady-state facts — stay silent and keep
looping): a full queue, a backlog of any size, a PR SHIP cannot merge, a loop
idling, a bug REVIEW found. Those get pulled on demand. Pushing them is what
teaches people to ignore the channel.

### Every budget stop is a proper wind-down; only some reach a human

- `WIND-DOWN (pacing)` (5h ≥ `fiveHourPausePct`) → `down` → write the epoch from
  the verdict's `resets_at=` to `<cacheDir>/cnc/paced-until` (if that epoch is 0
  or already past, write now+30min so the marker cannot thrash) → keep looping.
  Each tick, if the marker exists and now ≥ it, **re-run the governor first**:
  on `HALT`, `weekly-halt`, or `UNKNOWN`, delete the marker and stay down;
  otherwise `up` and delete it. The marker is what makes the re-up survive a
  context compaction. **Nobody is told — this self-heals.**
- `WIND-DOWN (halt)` (weekly grew past the envelope) → `down` → delete any
  `paced-until` (never auto-re-up past a weekly ceiling) → tell the human.
- `WIND-DOWN (weekly-halt)` (weekly-absolute ≥ `weeklyHaltAbsPct`) → `down` → no
  auto-re-up → tell the human. Weekly resets weekly; they re-up after.
- `WIND-DOWN (ci-halt)` (CI ≥ `ciUsedMaxPct`) → `down` → tell the human. CI
  minutes reset **monthly**, so this does NOT self-heal like 5h pacing.
- `UNKNOWN` → the Claude meter is unreadable. **Hold posture; never auto-re-up.**
  Check the exporter and that a live Claude session is rendering a statusline.
- A vendor over its tap → **not a stop.** Message the loops to ease off it.

**Invariant: every budget report states the CNC's own share.** The meters are
account-wide — fleet plus you plus whatever the human is doing in another window
— and a report that quietly attributes all of it to the loops blames them for
someone else's usage.

## Operating notes

- **Never run two SHIPs or two REVIEWs.** One pane per loop; `up` refuses if the
  loop is already tracked.
- Loops run under **auto mode** with an explicit allowlist in
  `.claude/settings.json`. Keep destructive operations deny-listed — direct
  pushes to the base branch, repo deletion, anything that triggers a deploy.
  `--dangerously-skip-permissions` is the wrong tool here: these sessions run
  unattended for hours.
- The CNC works from the main checkout and never from a loop's worktree.
