# herd-loop

A continuous dev fleet for any repo. Three long-lived Claude Code sessions —
**WRITER**, **REVIEW**, **SHIP** — pass work through GitHub label queues while a
cost governor paces them against your actual Claude quota. A fourth channel,
**ASK**, is spawned on demand when the fleet needs a human and torn down when it
does not.

Generalized from a production fleet that ran a single project for months. Every
project-specific fact — check commands, branch names, labels, vendors, budgets —
now lives in one config file that `setup` writes for you.

## What it actually does

```
you (any tab, or a phone via Remote Control)
   │ instructions + specs                             ▲ quiet by default
   ▼                                                  │
 WRITER ── PR (non-draft) ───────► [queue:review] ──► REVIEW
   ▲                                                  │
   ├──◄── [review:fail] + findings ◄──────────────────┤
   │                                                  ▼
   │                                 [review:pass] ──► SHIP ──merge──► main
   └──◄── [loop:build] work orders ◄── SHIP
```

- **WRITER** writes everything and owns each PR until it passes: fixes, rebases,
  re-queues. One consolidated PR per 1-5 hours of work. Never merges.
- **REVIEW** is the gate. It actually runs your check commands (capturing real
  exit codes, not grepping logs), fans out review lenses, and — if you enable
  the browser lane — drives your app through Playwright to look at what changed.
  It files a pass/fail verdict and never fixes code. When the queue is empty it
  does not go quiet: it exercises the project and files findings, which become
  the fleet's own work source.
- **SHIP** is the only agent that merges. It gates `review:pass` PRs, cuts specs
  and the issue backlog into scoped work orders, and triages findings.
- **ASK** authors the questions. Anything in the fleet can file raw material;
  ASK researches it and rewrites it into a question answerable by someone who
  has read none of the context, then blocks on the answer so nothing else has to.

Nothing coordinating lives in a conversation. Queues are GitHub labels, per-loop
state is on disk, and each loop keeps its own long-living branch. A cold session
with zero context can run `up` and get the whole fleet back.

## Requirements

- **[herdr](https://github.com/chensagi/herdr)** — the fleet runs as herdr tabs
  and panes. Every command must be run from inside herdr (`HERDR_ENV=1`).
- **Claude Code** with a plan that exposes rate limits in the statusline (that
  payload is what the cost governor reads).
- **`gh` CLI**, authenticated, with write access to the repo. The label queue is
  the coordination substrate.
- **git** with worktree support, **python3**, **bash**.
- Optional: **vendor CLIs** (`codex`, `grok`, `agy`, …). Each runs on its own
  quota, so routing work to one spares the shared Claude pool the whole fleet
  lives on. Without them everything falls back to Claude subagents — it works,
  but it costs more and the budget gates matter more.
- Optional: the **Playwright MCP server** for the REVIEW browser lane.

## Install

```bash
/plugin marketplace add chensagi/metis
/plugin install herd-loop@metis
```

## Set up a repo (the setup phase)

From inside herdr, in your project:

```
/herd-loop setup
```

It runs as a conversation: it detects what it can, shows you, confirms the parts
where a wrong guess costs real work, and only then writes. Under the hood:

```bash
T="${CLAUDE_PLUGIN_ROOT}/skills/herd-loop/tools"

bash $T/setup.sh detect     # package manager, check commands, default branch, vendors
bash $T/setup.sh init       # writes .claude/herd-loop.json
bash $T/setup.sh labels     # creates the queue labels on GitHub
bash $T/setup.sh exporter   # installs the Claude usage meter
bash $T/setup.sh doctor     # preflight; exit 2 = not ready, with reasons
```

`doctor` **fails closed** — anything it cannot verify is reported as not-ready
rather than assumed fine. Three sessions running unattended against a broken
gate is the failure it exists to prevent.

**Commit `.claude/herd-loop.json`.** Loops read it from their own worktrees, so
an uncommitted config is invisible to every one of them.

## Configure

`setup.sh init` writes this; edit anything it guessed wrong.

```json
{
  "project": "myapp",
  "defaultBranch": "main",
  "worktreeRoot": "~/projects",
  "telemetryDir": ".herd-loop/telemetry",
  "specDir": ".metis/tasks",

  "loops": {
    "writer": { "enabled": true, "model": "sonnet", "effort": "high" },
    "review": {
      "enabled": true, "model": "opus", "effort": "high",
      "browser": {
        "enabled": true,
        "baseUrl": "http://localhost:3000",
        "startCommand": "npm run dev"
      }
    },
    "ship": { "enabled": true, "model": "opus", "effort": "high" },
    "ask":  { "enabled": true, "model": "sonnet", "effort": "medium" }
  },

  "checks": {
    "install": "npm ci --ignore-scripts",
    "commands": [
      { "name": "typecheck", "run": "npm run typecheck" },
      { "name": "lint",      "run": "npm run lint" },
      { "name": "test",      "run": "npm test" }
    ]
  },

  "labels": {
    "queue": "queue:review", "pass": "review:pass", "fail": "review:fail",
    "build": "loop:build", "claim": "claimed:ship",
    "hold": "hold", "human": "human-required", "finding": "finding"
  },

  "vendors": ["codex", "grok"],

  "budget": {
    "fiveHourPausePct": 25,
    "weeklyHaltAbsPct": 75,
    "weeklyEnvelopePts": 25,
    "vendorTapFiveHourPct": 25,
    "vendorTapWeeklyPct": 75,
    "ciUsedMaxPct": 75,
    "ciIncludedMinutes": 2000,
    "contextRotateK": 400
  },

  "cnc": { "intervalMin": 30, "auditEvery": 3, "askSpawnThreshold": 5 }
}
```

### The keys that matter most

| Key | Why it matters |
|-----|----------------|
| `checks.commands` | The gate every PR must pass. A command your project does not have stalls the fleet on its first run; a missing one lets unverified code through. Get this right before anything else. |
| `loops.*.model` | Cost tiering. WRITER orchestrates vendors so it rarely needs the strong model; REVIEW and SHIP hold the two gates worth paying for; ASK only relays. |
| `budget.*` | The brakes. `fiveHourPausePct` self-heals (the fleet comes back at the reset). `weeklyHaltAbsPct` and `ciUsedMaxPct` do not — those stop the fleet and tell you. |
| `vendors` | Only list CLIs actually on your PATH. A configured-but-missing vendor fails at dispatch time inside a loop nobody is watching. |
| `worktreeRoot` | Must be OUTSIDE the repo. A nested worktree gets picked up by your test runner, your linter, and every recursive glob. |

### Vendors with an unusual quota screen

A vendor entry can be an object instead of a name, so a CLI the plugin has never
seen needs no code change. `mode` matters: these screens disagree about whether
their number counts up or down, and reading one as the other inverts the gate —
a vendor with 10% left would look 10% used.

```json
"vendors": [
  "codex",
  { "name": "mytool", "cli": "mytool", "readyPattern": "MyTool v",
    "usageCommand": "/quota", "metricPattern": "Weekly", "mode": "percent-left" }
]
```

## Run it

```
/herd-loop            # launch the fleet, then this session becomes the watcher
/herd-loop status     # per-loop state, last heartbeat, queue depths
/herd-loop down       # graceful wind-down (waits for each loop's SAFE_STOP ack)
/herd-loop retro      # read back the telemetry record
```

Type into any loop's tab to steer it directly — that is priority zero for that
loop. Run `/remote-control` in a pane to steer from your phone.

### What you will and will not hear

**Quiet by default; silence means healthy.** Two voices reach you, and neither
freezes the watcher:

- **ASK** holds a question open on your phone *while the fleet keeps running*.
- **The CNC** speaks only *after winding the fleet down*, for a real stop
  (budget ceiling, base branch broken, multiple loops dead).

Steady-state facts — a full queue, a backlog, a PR that will not merge — are
never pushed at you. You pull them with `status` or `retro`. That restraint is
deliberate: a channel that reports everything is a channel you learn to ignore.

## How the budget brake works

The governor reads Anthropic's own rate-limit numbers out of the Claude Code
statusline payload (that is what `setup.sh exporter` installs a tee for). Every
tick it prints one of:

| Verdict | Meaning | Self-heals? |
|---------|---------|-------------|
| `OK` | keep going | — |
| `WIND-DOWN (pacing)` | 5-hour window past `fiveHourPausePct` | **yes** — comes back at the reset, nobody is told |
| `WIND-DOWN (halt)` | weekly grew past the fleet's envelope | no — you re-up |
| `WIND-DOWN (weekly-halt)` | weekly-absolute past `weeklyHaltAbsPct` | no — weekly reset |
| `WIND-DOWN (ci-halt)` | CI minutes past `ciUsedMaxPct` | no — CI resets monthly |
| `UNKNOWN` | the meter is unreadable — hold, never auto-re-up | — |

Every wind-down is a proper SAFE_STOP handshake, never a kill.

**An unreadable meter never gates, but is always reported.** A missing meter is
not evidence of overspend, so it will not stop the fleet — but the governor
prints an `UNMETERED (n): …` line and files one question naming exactly what is
now unmetered and what that costs. The alternative is the quiet failure: a key
disappears, the governor prints "unknown", and the fleet spends against a
ceiling nobody is measuring.

## Files it creates

| Path | What |
|------|------|
| `.claude/herd-loop.json` | project config (commit this) |
| `<telemetryDir>/<loop>/<date>/` | committed flight recorder: tasks, workers, heartbeats |
| `~/.cache/herd-loop/<project>/` | live state: panes, per-loop state, ask queue, meters |
| `<worktreeRoot>/<project>-loop-<name>` | one long-living worktree per loop |
| `~/.claude/statusline-tee.sh` | the usage-meter wrapper (backs up any existing one) |

Loop branches are `<defaultBranch>_<loop>` and carry that loop's telemetry
commits. They are merged, never reset.

## Troubleshooting

**`not inside herdr (HERDR_ENV != 1)`** — open the herdr console and run from a
tab inside it.

**The governor says `UNKNOWN` / the meter is unreadable** — run
`setup.sh exporter` and keep at least one Claude session live and rendering a
statusline. The meter refreshes about every 10 seconds from any live session.
If you use a custom statusline renderer, edit the last line of
`~/.claude/statusline-tee.sh` — it ends by piping to `ccstatusline`.

**A loop shows RUNNING but nothing moves** — run
`bash $T/launch.sh reap --dry-run`. Two signatures show up: a loop that parked
itself (wrote its own ack and is waiting for a replacement nobody created) and a
wedged session (live pane, stale heartbeat). The first is auto-rotated; the
second is report-only unless you pass `--include-stale`, because its remedy
discards whatever was mid-turn.

**`down` says NO ACK** — that loop is still running on purpose. Check its pane;
it may be mid-task. `down --force <loop>` is the deliberate escape hatch.

**A merge left a dead remote branch** — always merge through `merge-pr.sh`.
`gh pr merge --delete-branch` deletes the *local* branch first, and a loop's
worktree pins it, so gh errors out before the remote delete ever happens.

**Two sessions tried to merge the same PR** — that is what the claim label
prevents. A claim older than 3 hours is treated as a dead session and is
reclaimable.

## License

MIT
