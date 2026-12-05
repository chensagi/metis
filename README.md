# Metis

![Metis Logo](assets/images/metis-logo.jpg)

A plugin store for Claude Code. Each plugin installs on its own, owns its own config, and assumes nothing else is present.

| Plugin | What it does |
|---|---|
| **[`herd-loop`](plugins/herd-loop)** | Runs your repo continuously. Three long-lived Claude sessions ship, review and merge work through GitHub label queues, supervised by a watcher that paces them against your real Claude quota — and pages your phone when it needs you. |
| **[`ios-qa`](plugins/ios-qa)** | Spec-driven visual QA for iOS apps. Verifies acceptance criteria on-device, applies an opinionated User Complaint Filter, and fixes what it can. |
| **[`add-smackintosh-pack`](plugins/add-smackintosh-pack)** | Makes sound packs for Smackintosh, the meme soundboard for Mac: finds or uses your sounds, adds a GIF to each, and sends a pack to the in-app pack store. |

```bash
/plugin marketplace add chensagi/metis
/plugin install herd-loop@metis
/plugin install ios-qa@metis
/plugin install add-smackintosh-pack@metis
```

---

# herd-loop

Most agent tooling gives you a run that finishes. This gives you a **fleet that keeps going** — through context compaction, session expiry, a closed laptop, and a budget ceiling.

```
you (any tab · or your phone over Remote Control)
   │  instructions + specs                             ▲ quiet by default —
   ▼                                                   │  silence means healthy
 WRITER ── PR ──────────────► [queue:review] ──► REVIEW
   ▲   (your own non-draft PRs                         │  checks · review lenses
   │    enter the same queue)                          │  · Playwright on the app
   ├──◄── [review:fail] + findings ◄───────────────────┤
   │                                                   ▼
   │                                  [review:pass] ──► SHIP ──merge──► main
   └──◄── [loop:build] work orders ◄── SHIP                    │
          (cut from your specs, findings,                      ▼
           and the open issue backlog)         REVIEW is never dark: it exercises
                                               the project whenever the queue empties
```

**Nothing coordinating lives in a conversation.** Queues are GitHub labels, per-loop state is on disk, each loop keeps its own long-living branch. A cold session with zero prior context can run `up` and get the entire fleet back.

## The four sessions

| | Owns | Never |
|---|---|---|
| **WRITER** | All writing — code, tests, docs, content. Owns each PR until it passes: fixes, rebases, re-queues. One consolidated PR per 1–5h of real work. | Merges |
| **REVIEW** | The quality gate. Runs your checks for real, fans out review lenses, drives the app in a browser, files pass/fail + findings. | Fixes code, merges |
| **SHIP** | The only merger. Gates passing PRs, cuts specs and the backlog into work orders, triages findings, audits the fleet. | Feature work |
| **ASK** | Not a standing loop. Spawned on demand when questions pile up or something hard-blocks — it *authors* each question, then holds it open on your phone. | Originate anything |

## The work ladder

A loop is idle only when **every** rung is empty:

```
review:fail  →  queue:review  →  loop:build  →  issue backlog  →  findings  →  maintenance floor
```

When the ladder runs dry, REVIEW starts exercising the project and filing findings — which become SHIP's work orders, which become WRITER's next PR. **The fleet feeds itself** when you haven't fed it a spec.

## Lanes

Each loop runs strictly ordered lanes, so it always knows what to do next.

**SHIP** — merge lane (gate + merge, oldest first) → work-order lane (only while open orders < 2, the backpressure that stops runaway planning) → triage lane (cluster findings, park real decisions) → steward lane (prune branches, audit whether loops actually delegate).

**REVIEW** — the review pass (checks → lenses → browser → one verdict transaction), then the **exploratory lane** when the queue empties: run the project, hunt flaky tests, feed bad input, audit dependencies, find dead code.

**WRITER** — your direct instructions → failed PRs → unlabeled PRs → work orders → the maintenance floor.

**The browser lane.** When `setup` detects a web framework it wires REVIEW to drive your app through **Playwright** — snapshot before and after the change path, watch the console, attach screenshots to the verdict. That's the difference between reviewing a diff and reviewing what a user will see.

## Steering it

- **Type into any loop's tab.** Your input is priority zero for that loop; it preempts at the next safe point.
- **Remote Control puts a pane on your phone.** Run `/remote-control` in it and open the session URL it prints — then you can steer the fleet, or answer its questions, from anywhere. The launcher does this for you on the ASK pane, so questions reach your phone without setup; you just attach a device once.

  Use the **full `/remote-control`**, not the `/rc` alias — the alias trips slash-command autocomplete, so Enter picks a menu item instead of submitting. The launcher learned that the hard way.

## The CNC — what watches the fleet

Launching makes your session the **CNC**: a light watcher on a cron tick, not a babysitter. Every tick it reads queue depths, checks each loop is alive, runs the cost governor, refreshes vendor routing, and spawns ASK only if the question queue warrants it. Every few ticks it runs a deeper audit — is each loop actually delegating? Shipping or idling? Over its context band?

Its main lever is **coaching a loop directly**, not interrupting you. It also catches two failure modes `status` cannot:

- **A loop that parked itself** — wrote its own stop-ack and is waiting for a replacement nobody created. `status` calls it RUNNING while its queue quietly freezes. Auto-rotated.
- **A wedged session** — live pane, stale heartbeat, no wakeup armed. Reported, never force-closed by default, because the remedy discards whatever was mid-turn.

**The CNC never blocks itself.** `AskUserQuestion` freezes the session that calls it, so a watcher that asks you something goes blind while the fleet keeps spending. Instead questions go to a file queue that a disposable ASK session drains.

## The cost governor

The one thing standing between an unattended fleet and your weekly quota. It reads Anthropic's own rate-limit numbers out of the Claude Code statusline, and every tick returns a verdict the CNC must obey:

| Verdict | Meaning | Self-heals? |
|---|---|---|
| `OK` | keep going | — |
| `WIND-DOWN (pacing)` | 5-hour window past its gate | **yes** — comes back at the reset, you are never told |
| `WIND-DOWN (halt)` | weekly grew past the fleet's envelope | no |
| `WIND-DOWN (weekly-halt)` | weekly-absolute past its ceiling | no — weekly reset |
| `WIND-DOWN (ci-halt)` | CI minutes past their ceiling | no — CI resets monthly |
| `UNKNOWN` | meter unreadable — hold, never auto-re-up | — |

Every wind-down is a **graceful handshake**, never a kill: the launcher relays the order and waits for each loop to park its work, push its telemetry and touch an ack file. No ack, no close.

**An unreadable meter never gates, but is always reported.** A missing meter isn't evidence of overspend — so it won't stop the fleet — but the governor prints `UNMETERED (n): …` and files a question naming exactly what is now unmetered and what that costs. The alternative is the quiet failure: a key expires, the meter reads "unknown", and the fleet spends against a ceiling nobody is measuring.

## Vendor-first delegation

Vendor CLIs (`codex`, `grok`, and friends) run on **their own quota**. Every task routed to one spares the shared Claude pool all three loops live on. Loops stay meter-blind — the CNC writes a routing verdict each tick and loops obey it, falling back to Claude subagents only when a vendor is tapped or unavailable. `vendors.sh` is your one-line switch for who's allowed, as a quarantine with an expiry so a forgotten policy heals itself.

## What you hear, and when

Quiet by default. Two voices reach you and neither freezes the watcher:

- **ASK** holds a question on your phone *while the fleet keeps running*. It researches the issue first and rewrites it into something answerable by someone who has read none of the context — with real options, not "Build it / Defer / Won't fix".
- **The CNC** speaks only *after winding the fleet down*, for a genuine stop.

A full queue, a backlog, a PR that won't merge, a bug REVIEW found — none of those interrupt you. You pull them with `status`. A channel that reports everything is a channel you learn to ignore.

## Using it

```bash
/herd-loop setup     # detect your checks, branch and vendors; write config; create labels
/herd-loop           # launch the fleet; this session becomes the CNC
/herd-loop status    # per-loop state, last heartbeat, queue depths
/herd-loop down      # graceful wind-down, waits for every loop's ack
/herd-loop retro     # read back the committed telemetry
```

`setup` is a conversation, not a form — it detects your package manager, check commands, default branch and installed vendor CLIs, confirms the parts where a wrong guess costs real work, then writes `.claude/herd-loop.json`. Its `doctor` fails closed: anything it can't verify is reported as not-ready, because three sessions running unattended against a broken gate is the failure worth preventing.

**Requires** [herdr](https://github.com/chensagi/herdr) (the fleet runs as herdr tabs), `gh`, and a Claude plan that exposes rate limits in the statusline — that payload *is* the budget brake. Full configuration, budget tuning and troubleshooting: [`plugins/herd-loop/README.md`](plugins/herd-loop/README.md).

---

# ios-qa

Verifies what a user will actually see, on a real simulator.

```bash
/ios-qa 130                  # verify a task spec's acceptance criteria on-device
/ios-qa --from-pr 42         # scope the scan to what a PR changed
/ios-qa smoke                # quick pass over your configured screens
/qa 42                       # enter/exit/refresh a PR QA session, stash-safe
/qa-batch                    # iterate open PRs, post findings, auto-label clean ones
/ios-fixer                   # root-cause analyzer, called on escalation
```

It reads your spec, drives the app, and applies a **User Complaint Filter** — the things a real person would notice and complain about, not what a linter flags. Findings come back tiered, with screenshot evidence, and simple issues get fixed directly. iPad mode adds rotation and reflow checks against an explicit allow-list.

**Requires** macOS with Xcode, `idb`, and `gh`. Bundles the [`ios-simulator`](https://www.npmjs.com/package/ios-simulator-mcp) MCP server, so there's no separate MCP setup. Configuration: [`plugins/ios-qa/README.md`](plugins/ios-qa/README.md).

---

## Repository layout

```
metis/
├── .claude-plugin/marketplace.json
├── plugins/
│   ├── herd-loop/
│   │   └── skills/herd-loop/
│   │       ├── SKILL.md        # the console + the CNC routine
│   │       ├── loops/*.md      # writer / review / ship / ask charters
│   │       └── tools/*.sh      # setup, launcher, governor, telemetry, merge
│   └── ios-qa/
│       ├── .mcp.json           # bundles ios-simulator-mcp
│       └── skills/<skill>/SKILL.md
├── docs/
├── CLAUDE.md
└── README.md
```

## Contributing

The bar for living here is that a plugin has done real work on a real project. Conventions are in [`CLAUDE.md`](CLAUDE.md). Every plugin is self-contained — it owns its config, its defaults and its docs, and never assumes another plugin is installed.

This repo used to ship a `metis` orchestration plugin; it was removed in v1 — see [`docs/metis-core.md`](docs/metis-core.md).

## License

MIT

---

# add-smackintosh-pack

Makes sound packs for Smackintosh, the meme soundboard for Mac. Ask in plain words ("make me a SpongeBob pack with a GIF on each sound", "put my cat recordings in the pack store") and Claude finds or uses the sounds, adds a GIF to each, and sets the pack up, using only tools every Mac has. A pack for the store gets a license note for every file and a pull request, after you say yes. Details: [plugins/add-smackintosh-pack](plugins/add-smackintosh-pack).
