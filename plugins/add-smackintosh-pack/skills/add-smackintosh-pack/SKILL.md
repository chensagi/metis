---
name: add-smackintosh-pack
description: Use when someone wants a Smackintosh sound pack (the meme soundboard for Mac), more sounds or GIFs in one, or wants to contribute a pack to Smackintosh's in-app pack store. Triggers include "make a SpongeBob pack for Smackintosh", "add more Dio", "fart sounds", "put a GIF on each sound", "share my recordings in the Smackintosh store", "contribute a pack".
---

# Adding a Smackintosh sound pack

A pack is a folder of short sounds. Each sound can have a GIF that pops up while it plays.

```
~/Library/Application Support/Smackintosh/Sounds/<Pack_Name>/
  goodbye-jojo.mp3        sound: .mp3 .m4a .wav .aiff .caf
  goodbye-jojo.mp3.gif    its GIF: the sound's full file name + ".gif"
```

Name the pack folder with letters, numbers and `_` (`Cat_meows`, `Dio_Real`). The apple's title comes from the file name (`goodbye-jojo.mp3` shows "Goodbye jojo"), so name files lowercase, words joined by `-`, ASCII only.

The app does not watch this folder. After adding files, tell the user to press **Refresh packs** (the round arrow in Edit packs) or reopen the app.

## First decide: personal or store

| The user wants… | Kind | What may go in |
|---|---|---|
| Sounds on their own Mac | **Personal pack** | Anything they want for themselves, including clips from shows, games and memes |
| To share it in the app's pack store | **Store pack** | Only what may be shared: their own recordings, sounds made by code, CC0 sounds, CC-BY sounds with credit. Never clips cut from shows, games, films or songs |

A personal pack can never become a store pack by renaming it. If a store pack needs a sound that may not be shared, leave that sound out and tell the user why.

## Tools: only what every Mac has

Use `curl`, `afinfo`, `afconvert`, `afplay`, `shasum`. No ffmpeg, no Homebrew. Every command here runs in zsh and in macOS's bash 3.2 (no `declare -A`).

Download into a new empty folder per job, never straight into the pack:

```bash
PACK="$HOME/Library/Application Support/Smackintosh/Sounds/Minecraft"; mkdir -p "$PACK"
JOB=$(mktemp -d)
curl -sfL -A "Mozilla/5.0" -o "$JOB/raw1.mp3" "https://www.myinstants.com/media/sounds/<file>.mp3"
```

`-f` makes a failed download an error instead of an HTML page saved as a sound.

## Personal pack

1. **Find sounds.** myinstants.com has most memes, characters and games. Its search page lists relative paths; add the host:
   ```bash
   curl -sfL -A "Mozilla/5.0" "https://www.myinstants.com/en/search/?name=dio+brando" \
     | grep -oE '/media/sounds/[^"]+\.mp3' | sort -u
   ```
   Pick lines by their file names, skip other characters' lines and remixes. Aim for 6 to 15 sounds.
2. **Check each download.** `afinfo f.mp3` must succeed (it refuses a saved web page), and its `estimated duration` line gives the length. Keep 1 to 6 seconds. Skip longer ones, or tell the user they can trim it in the app (Add sound, then Import has trimming).
3. **Drop repeats.** Same bytes = same clip, and the pack may already have it:
   ```bash
   find "$JOB" "$PACK" -maxdepth 1 -type f ! -name '*.gif' -exec shasum -a 256 {} + 2>/dev/null \
     | sort | awk 'seen[$1]++ {print "repeat:", $2}'
   ```
4. **Clean downloaded files** (removes the downloaded tags; works on every clip we tried). The user's own files in an allowed format need nothing:
   ```bash
   afconvert -f m4af -d aac "$JOB/raw1.mp3" "$JOB/goodbye-jojo.m4a"
   ```
   Do not add `-b`: a bitrate fails on some clips with `'!dat'`.
5. **Copy in without overwriting.** `[ -e "$PACK/$name" ] || cp "$JOB/$name" "$PACK/"`. Never delete a user's sound: move it to the Trash (`mv "$f" ~/.Trash/`) and say so.
6. **Add GIFs** (below), then tell the user to press Refresh packs.

## GIFs

1. Search Tenor: `curl -sfL -A "Mozilla/5.0" "https://tenor.com/search/dio-goodbye-jojo-gifs"` and pull ids with `grep -oE 'media.tenor.com/[A-Za-z0-9_-]{11}AAAA[A-Za-z]/[a-z0-9-]+\.gif'`. No hits: try other words (the character, the line, the scene). Don't switch to other GIF sites.
2. Download the small version: turn a match into its link with `sed -E 's|(media\.tenor\.com/[A-Za-z0-9_-]{11})AAAA.*|https://\1AAAAd/x.gif|'`, then `curl -sfL -o x.gif <link>`.
3. **Look at it before using it.** The name lies often. `sips -s format png x.gif --out first.png` saves the first frame; read that picture. It must show the moment the sound is about. If the first frame is blank or a title card and you can't tell, pick another GIF.
4. Limits the app enforces: at most 10 MB, 2000 px wide or tall (`sips -g pixelWidth -g pixelHeight x.gif`), 300 frames (`python3 -c "import sys;print(open(sys.argv[1],'rb').read().count(b'\x21\xf9\x04'))" x.gif`).
5. Save it as `<sound file>.gif` next to the sound. If one is already there, it may be the user's: ask before replacing it, and move the old one to the Trash.

GIFs from Tenor are for personal packs only.

## Store pack

Store packs live in the Smackintosh source at `packs/<Pack_Name>/` (repo `chensagics/smackintosh`). Work in a clone of it: ask the user where theirs is, or offer to clone it, with a `pack.json` that says where every file came from. The store refuses a pack whose files don't match it.

```json
{
  "id": "cat-meows",
  "name": "Cat meows",
  "about": "One cat, many opinions.",
  "version": "1.0.0",
  "sounds": [
    {
      "file": "angry-meow.m4a",
      "name": "Angry meow",
      "sha256": "<shasum -a 256 angry-meow.m4a | cut -c1-64>",
      "license": {
        "source": "Recorded by the pack's author",
        "terms": "The author's own recording, shared for Smackintosh under CC0",
        "prompt": "Recorded on an iPhone, 2026",
        "date": "2026-12-05"
      }
    }
  ]
}
```

- **Ask the user first** that the recordings are theirs and that they agree to share them under the terms you write (CC0 unless they say otherwise).
- Sounds made by a script: `.wav` is fine as it is. Put the script in the job folder, and say in `prompt` what it makes (for example "python3 wave script: a 0.3 s square-wave beep").
- `id`: small letters, numbers, dashes, matching the folder (`Robot_beeps` → `robot-beeps`). `version`: like `1.0.0`; raise it when anything changes.
- Every sound and every GIF needs `source`, `terms`, a `url` (where it was downloaded) or a `prompt` (how it was made), and a `date` (today, YYYY-MM-DD).
- `sha256` is taken from the final file in the pack folder, after any converting. Change the file, recompute it.
- A GIF may go in a store pack only if it may be shared too (drawn or filmed by the author, made by code, or CC0). Tenor GIFs may not. Its file sits beside the sound (`angry-meow.m4a.gif`) and is listed inside the sound:
  ```json
  "gif": { "sha256": "<of angry-meow.m4a.gif>", "license": { "source": "Filmed by the pack's author", "terms": "The author's own video, shared under CC0", "prompt": "Phone video of the cat", "date": "2026-12-05" } }
  ```
- Every sound or GIF file in the folder must be listed; nothing else may be.
- A file that may not be shared gets `"hold": "<why>"` in its license, and the whole pack stays out of the store until it is gone.

Check the pack from the root of the clone. It needs Go (from go.dev); if `go` is missing, tell the user instead of skipping the check. It prints every problem, and `LEFT OUT` for a pack on hold. It passed when it exits 0, prints no line about your pack (lines about other packs are fine), and the output folder holds `<id>-<version>.zip`:

```bash
go run ./cmd/makecatalog "$(mktemp -d)"
```

### Sending it in

Sharing is public: ask the user before each of these steps.

1. Branch: `git switch -c pack/<id>`.
2. Commit only the new `packs/<Pack_Name>/` folder.
3. Open a pull request with `gh pr create`. Say in it where every file came from, and that the check passed.

The pack shows up in the store after a maintainer reviews and merges it.

## Spoken-language packs

Made with the Mac's own voices by `scripts/seed-language-packs.sh` in a clone of the Smackintosh source (the one place to change them). The script deletes and remakes every pack it writes to: first check that the user has no pack of that name they want to keep.

1. List voices: `say -v '?' | awk '/ ja_JP /'`. Older native voices (Kyoko, Paulina, Thomas, Anna, Milena, Carmit) sound real; the newer multi-language ones sound dubbed.
2. Write 15 lines: 2 or 3 pain sounds, 5 to 7 native curses, 2 or 3 threats, 1 or 2 "what are you doing?", one comic line. Write what a native speaker really shouts when slapped, not phrasebook lines.
3. Two good voices: make `<Language> (<Voice>)` packs with the same lines and let the user pick. Then rename the winner to `<Language>`, remove the others, add the voice to `recommendedVoices` in `frontend/src/lib/voiceMeta.ts`, and keep one line in the script.

## Report back

Pack name and folder, how many sounds and GIFs, where they came from, anything skipped and why, and "press Refresh packs to see them".

## Common mistakes

| Mistake | What happens |
|---|---|
| Using ffmpeg | Not on most Macs; with `2>/dev/null` the pack silently comes out empty |
| `declare -A` | Fails in macOS's bash 3.2 |
| `curl` without `-f` | A 404 page gets saved as `sound.mp3` |
| Putting show or game clips in a store pack | Not ours to share; the store must refuse them |
| Trusting a GIF's name | Wrong pictures on sounds; always look at a frame |
| Overwriting or deleting the user's files | Lost sounds; copy only into free names, move to the Trash |
| Treating the user's own recordings as "use the Record tab" | Their files are fine for both kinds of pack; add them as files |
