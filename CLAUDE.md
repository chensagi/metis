# Metis

A marketplace of standalone Claude Code plugins. This file is the working
convention for the repo itself, not a framework specification — there is no
shared runtime here, and nothing in this repo is a platform for anything else.

## What lives here

| Plugin | Status |
|---|---|
| `plugins/herd-loop` | A continuous WRITER / REVIEW / SHIP fleet, run inside herdr, paced by a cost governor |
| `plugins/ios-qa` | Spec-driven visual QA through the iOS Simulator |
| `plugins/add-smackintosh-pack` | Makes Smackintosh sound packs, with GIFs, and sends them to its pack store (on a branch until it has run) |

A `metis` plugin used to live here too — an orchestration framework with
`/swarm`, `/task`, a capability registry and profile bundles. It was removed;
the tree is at the `v0-metis-core` tag. Do not resurrect parts of it
piecemeal. If something in it turns out to be worth having, rebuild it
deliberately inside a plugin that has earned its place.

## The rules that matter

**Every plugin is self-contained.** It owns its config file, its defaults and
its docs, and it never assumes another plugin is installed. If two plugins need
the same thing, each carries its own copy — a shared convention that only one
of them creates is the coupling that made the last version brittle. The one
concession is *detecting* a legacy path (`.metis/tasks`) so old repos keep
working; nothing here creates it.

**Ship what has run.** A plugin belongs in the marketplace once it has done
real work on a real project. Designed-but-unrun code is what this repo is
recovering from, so keep it on a branch until it has a track record.

**Prefer removing over deprecating.** With no external users, a deprecation
banner is just a second thing to maintain. Delete it, tag it, and say so in the
README.

**Comments carry the reason, not the mechanics.** The valuable comments in
these plugins each encode a specific failure — why merge authority is the PR's
own `MERGED` state and never branch ancestry, why an unreadable meter must
never gate. A future reader who deletes the rule will re-cause the failure, so
the reason has to survive next to the code.

## Adding or changing a plugin

1. `plugins/<name>/.claude-plugin/plugin.json` — name, description, version,
   author, license.
2. `plugins/<name>/README.md` — requirements, install, configuration, and a
   troubleshooting section for the failures you actually hit.
3. `plugins/<name>/skills/<skill>/SKILL.md` — YAML frontmatter with `name`,
   `description`, and `allowed-tools` when the skill needs a restricted set.
   The `description` is what routes a user's phrasing to the skill, so write it
   for matching, not for elegance.
4. Register it in `.claude-plugin/marketplace.json`.
5. Surface it in the root `README.md` — the table and a short usage section.

Bundled MCP servers go in `plugins/<name>/.mcp.json` so enabling the plugin is
the whole setup (see `ios-qa`).

## Shell tooling

Several plugins ship bash. Conventions that keep them portable:

- **macOS system bash 3.2**: no associative arrays, no `mapfile`.
- **Capture exit codes outside a pipe** — `OUT=$(cmd 2>&1); RC=$?`. A
  `cmd | tail` reports *tail's* status, and that masking is how a red check
  reads as green.
- **Never key a verdict off output text.** The word "passed" in a log is not an
  exit code.
- **Parse JSON with python3**, never with `grep`/`sed` over structure.
- A python heredoc occupies stdin, so read piped input *before* it.
- Inside `$( ... <<'PY' ... PY )`, avoid apostrophes entirely — bash can
  mis-parse one as an unterminated quote, comments included.

## Testing changes

There is no test runner. Verify the way the plugin will actually be used:

1. `bash -n` every script you touched.
2. Exercise the real entry points in a throwaway repo under the scratchpad —
   including the refusal paths, and confirm they return their documented exit
   codes.
3. For a skill, install the plugin in a test project and invoke it.
4. State plainly in the PR what you did *not* exercise. An untested path
   described as tested is worse than an untested path.
