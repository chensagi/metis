# Metis

Battle-tested Claude Code plugins.

Each plugin here installs on its own and stands on its own. There is no shared runtime, no bootstrap step, and no framework to learn — install the one you want and use it.

| Plugin | What it does |
|---|---|
| [`herd-loop`](plugins/herd-loop) | A continuous dev fleet: three long-lived Claude sessions (WRITER / REVIEW / SHIP) that pass work through GitHub label queues, paced by a cost governor that reads your real Claude quota. Runs inside [herdr](https://github.com/chensagi/herdr). |
| [`ios-qa`](plugins/ios-qa) | Spec-driven visual QA for iOS apps. Verifies acceptance criteria through the simulator, applies an opinionated User Complaint Filter, and fixes simple issues directly. |

## Install

```bash
/plugin marketplace add chensagi/metis
```

Then install whichever you need:

```bash
/plugin install herd-loop@metis
/plugin install ios-qa@metis
```

## herd-loop

A fleet that keeps going, rather than a run that finishes.

```
you                                               ▲ quiet by default
   ▼                                              │
 WRITER ── PR ──────────► [queue:review] ──► REVIEW
   ▲                                              │
   ├──◄── [review:fail] + findings ◄──────────────┤
   │                                              ▼
   │                             [review:pass] ──► SHIP ──merge──► main
   └──◄── [loop:build] orders ◄── SHIP
```

Nothing coordinating lives in a conversation: queues are GitHub labels, per-loop state is on disk, and each loop keeps its own long-living branch. A cold session with zero context can run `up` and get the whole fleet back.

```bash
/herd-loop setup     # detect your check commands, write config, create labels
/herd-loop           # launch the fleet; this session becomes the watcher
/herd-loop status    # per-loop state, last heartbeat, queue depths
/herd-loop down      # graceful wind-down — waits for each loop's SAFE_STOP ack
```

Requires [herdr](https://github.com/chensagi/herdr), `gh`, and a Claude plan that exposes rate limits in the statusline (that payload is the budget brake). See [`plugins/herd-loop/README.md`](plugins/herd-loop/README.md).

## ios-qa

```bash
/ios-qa 130          # verify a task spec's acceptance criteria on-device
/ios-qa smoke        # quick pass over your configured screens
/qa-batch            # iterate open PRs, post QA findings as comments
```

Requires macOS with Xcode, `idb`, and `gh`. Bundles the [`ios-simulator`](https://www.npmjs.com/package/ios-simulator-mcp) MCP server, so there is no separate MCP setup. See [`plugins/ios-qa/README.md`](plugins/ios-qa/README.md).

## What happened to the `metis` plugin

This repo used to ship a `metis` plugin — an orchestration framework with `/swarm`, `/task`, `/install`, a capability registry, and profile bundles. **It was removed.** The concept was sound; the implementation was not, and maintaining a framework nobody had validated was costing more than it returned.

If you were using it:

```bash
git clone https://github.com/chensagi/metis && cd metis
git checkout v0-metis-core -- plugins/metis-core
```

The tree is preserved at the `v0-metis-core` tag. It is not maintained.

Practical consequences:

- **`/plugin install metis@metis` no longer exists.** The marketplace is still `metis`; no plugin is. That collision is gone on purpose.
- **Nothing creates `.metis/` any more.** Both remaining plugins used to default their spec lookup there. They now probe `docs/specs`, then `specs`, and fall back to `.metis/tasks` only as a legacy path, so an existing repo keeps working — but point `taskDir` / `specDir` at a real directory and the guessing stops.

## Repository layout

```
metis/
├── .claude-plugin/
│   └── marketplace.json        # the marketplace manifest
├── plugins/
│   ├── herd-loop/
│   │   ├── .claude-plugin/plugin.json
│   │   ├── skills/herd-loop/
│   │   │   ├── SKILL.md        # the console + the watcher routine
│   │   │   ├── loops/*.md      # writer / review / ship / ask charters
│   │   │   └── tools/*.sh      # setup, launcher, governor, telemetry, merge
│   │   └── README.md
│   └── ios-qa/
│       ├── .claude-plugin/plugin.json
│       ├── .mcp.json           # bundles ios-simulator-mcp
│       ├── skills/<skill>/SKILL.md
│       └── README.md
├── CLAUDE.md                   # conventions for working in this repo
└── README.md
```

## Contributing

The bar for a plugin living here is that it has done real work on a real project. A plugin that has only been designed does not belong yet — that is the mistake this repo is recovering from.

Conventions are in [`CLAUDE.md`](CLAUDE.md). Every plugin is self-contained: it owns its config file, its defaults, and its documentation, and it never assumes another plugin is installed.

## License

MIT
