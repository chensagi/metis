# The `metis` plugin (removed)

Until August 2026 this repo shipped a plugin called `metis` — an orchestration
framework with `/swarm`, `/task`, `/install`, `/learn`, `/triage`, a capability
registry, and profile bundles. It was removed in the v1 reset.

The concept was sound. The implementation was not, and maintaining a framework
that had never been validated on real work cost more than it returned. It was
deleted rather than deprecated: with no external users, a deprecation banner is
just a second thing to maintain.

## Recovering it

The full tree is preserved at the `v0-metis-core` tag:

```bash
git clone https://github.com/chensagi/metis && cd metis
git checkout v0-metis-core -- plugins/metis-core
```

It is not maintained and will not be updated.

## What changed for anything that used it

- **`/plugin install metis@metis` no longer exists.** The marketplace is still
  `metis`; no plugin is. `metis` used to name the repo, the marketplace *and* a
  plugin, which is why that command stuttered. The collision is gone on purpose.
- **Nothing creates `.metis/` any more.** Both remaining plugins used to default
  their spec lookup there. They now probe `docs/specs`, then `specs`, and fall
  back to `.metis/tasks` only as a legacy path — an existing repo keeps working,
  but set `taskDir` / `specDir` explicitly and the guessing stops.
- **The PreCompact hook is gone.** It restored `/swarm` loop state after a
  context compaction and has nothing left to restore.

## What replaced it

Nothing, directly — and that is the point. The repo is now a marketplace of
standalone plugins with no shared runtime. `herd-loop` covers continuous
orchestration far better than `/swarm` did, because it keeps its state on GitHub
labels and disk rather than inside a conversation that can be compacted away.
