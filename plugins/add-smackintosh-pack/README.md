# add-smackintosh-pack

Make sound packs for Smackintosh, the meme soundboard for Mac. Ask for a pack in plain words, and Claude finds or uses your sounds, puts a GIF on each one, and sets the pack up. It can also send a pack to the app's built-in pack store, so everyone can download it.

## Requirements

- A Mac with Smackintosh installed.
- Nothing else for packs on your own Mac. It uses only tools every Mac has (`curl`, `afinfo`, `afconvert`, `shasum`, `sips`). No ffmpeg, no Homebrew.
- To send a pack to the store: a clone of the Smackintosh source, [Go](https://go.dev) to run the pack check, and the [GitHub CLI](https://cli.github.com) (`gh`) for the pull request.

## Install

```bash
/plugin marketplace add chensagi/metis
/plugin install add-smackintosh-pack@metis
```

## Use

Just ask:

- "Make me a SpongeBob pack for Smackintosh, with a GIF on each sound."
- "Add more Dio lines to my Dio pack."
- "I recorded my cat meowing. Put it in the Smackintosh pack store."

Then press **Refresh packs** (the round arrow in Edit packs), or reopen the app. The app doesn't notice new files on its own.

## Two kinds of pack

- **Your own pack** stays on your Mac. Anything goes, including clips from shows and games.
- **A store pack** is shared with everyone, so it may only hold sounds and GIFs that may be shared: your own recordings, sounds made by code, CC0, or CC-BY with credit. Every file gets a license note in `pack.json`, and the store refuses a pack whose files don't match it.

## Troubleshooting

| Problem | Fix |
|---|---|
| The new sounds don't show | Press Refresh packs in Edit packs, or reopen the app |
| `go: command not found` when checking a store pack | Install Go from go.dev, then run the check again |
| The check says a file "does not match its checksum" | The file changed after its `sha256` was written. Compute it again from the final file |
| The check says `LEFT OUT` | A file in the pack may not be shared (`hold` in its license). Remove it, or keep the pack for yourself |
| A search finds no sounds or GIFs | Try other words: the character, the line, the scene |
