#!/usr/bin/env bash
# ask.sh — THE way anything in the fleet reaches the human.
#
# Before a single entry point existed, only two producers could reach the
# operator. Everything else that needed a decision — a failing gate, a vendor
# refusal, a script, the CNC own findings — had no way in, so things reached the
# human by accident instead of by design.
#
#   ask.sh enqueue --from review \
#     --header "Schema change" \
#     --question "PR #42 drops the legacy users.email column..." \
#     --option "Drop it|the column goes; anything still reading it breaks at deploy" \
#     --option "Keep both|we dual-write for a release and drop it next cycle" \
#     [--hard-blocker] [--reply-to w5:p8P] [--ref https://...] \
#     [--research-hint "gh pr view 42 --comments"]
#
# FOUR PROPERTIES THIS MUST KEEP — they are the whole point:
#   1. NEVER BLOCKS THE PRODUCER. You enqueue and carry on; ASK does the waiting.
#      `AskUserQuestion` FREEZES the session that calls it. A watcher that calls
#      it goes blind — its timer cannot tick, so nothing supervises the fleet
#      while it keeps spending. That is the bug this whole channel exists to fix.
#   2. AUTHORED, NOT FORWARDED. Everything filed here is RAW MATERIAL. A shell
#      script cannot know what an issue is about, so the best it could ever emit
#      is a headline plus Build/Defer/Wont-fix — which asks a human to approve
#      something that was never stated. ASK is a model, and it rewrites the item
#      into a question answerable by someone who has read none of the context.
#      Hence needs_authoring:true on every item.
#   3. SPAWNS ONLY WHEN WARRANTED. `launch.sh ask` decides; this only files.
#   4. ANSWERS ROUTE HOME. --reply-to gets the answer relayed straight back to
#      the pane that asked, so a blocked loop does not wait for the next tick.
#
# Dedup is by question HASH, so re-filing an unchanged question is a no-op while
# a REVISED question is deliberately deliverable.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/config.sh"

die() { echo "ask.sh: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
ask.sh — the fleet channel to the human (never blocks the caller)

  ask.sh enqueue --from <producer> --header <short> --question <text>
                 --option "Label|What happens if chosen"   (repeatable, >=1)
                 [--hard-blocker]        spawn ASK now, do not wait for a full queue
                 [--reply-to <pane>]     relay the answer straight back here
                 [--ref <url>]           the artifact the question is about
                 [--research-hint <cmd>] how ASK should research it
                 [--multi]               allow multiple selections
                 [--dry-run]
  ask.sh list                 show the pending queue
  ask.sh answered             show answers not yet consumed
  ask.sh depth                print "<depth> <hard_blocker:0|1>"

Everything filed here is RAW MATERIAL. ASK authors it before a human sees it.
EOF
}

cmd_enqueue() {
  local from="" header="" question="" hard=0 reply="" ref="" hint="" multi=0 dry=0
  local opts_file; opts_file="$(mktemp)"
  while (( $# )); do
    case "$1" in
      --from)          from="${2:-}"; shift 2 ;;
      --header)        header="${2:-}"; shift 2 ;;
      --question)      question="${2:-}"; shift 2 ;;
      --option)        printf '%s\n' "${2:-}" >>"$opts_file"; shift 2 ;;
      --hard-blocker)  hard=1; shift ;;
      --reply-to)      reply="${2:-}"; shift 2 ;;
      --ref)           ref="${2:-}"; shift 2 ;;
      --research-hint) hint="${2:-}"; shift 2 ;;
      --multi)         multi=1; shift ;;
      --dry-run)       dry=1; shift ;;
      *) rm -f "$opts_file"; die "unknown flag: $1" ;;
    esac
  done
  [[ -n "$from"     ]] || { rm -f "$opts_file"; die "--from is required (who is asking)"; }
  [[ -n "$question" ]] || { rm -f "$opts_file"; die "--question is required"; }
  # A question with no choices is a status report, not a question — and status
  # reports are precisely what must NOT interrupt a human.
  [[ -s "$opts_file" ]] || { rm -f "$opts_file"; die "at least one --option is required"; }

  mkdir -p "$HL_ASK_QUEUE" "$(dirname "$HL_PAGED_FILE")" 2>/dev/null || true
  [[ -s "$HL_PAGED_FILE" ]] || printf '{}\n' >"$HL_PAGED_FILE" 2>/dev/null || true

  FROM="$from" HEADER="$header" QUESTION="$question" HARD="$hard" REPLY="$reply" \
  REF="$ref" HINT="$hint" MULTI="$multi" DRY="$dry" QUEUE="$HL_ASK_QUEUE" PAGEDF="$HL_PAGED_FILE" \
  python3 - "$opts_file" <<'PY'
import datetime as dt, hashlib, json, os, re, sys

opts_path = sys.argv[1]
env = os.environ
frm      = env["FROM"].strip()
question = env["QUESTION"].strip()
header   = (env.get("HEADER") or "").strip()
hard     = env["HARD"] == "1"
dry      = env["DRY"] == "1"
queue    = env["QUEUE"]
paged_f  = env["PAGEDF"]

options = []
for line in open(opts_path):
    line = line.rstrip("\n")
    if not line.strip():
        continue
    label, _, desc = line.partition("|")
    options.append({"label": label.strip(), "description": desc.strip()})

# A header is a CHIP on a phone screen, not a sentence. Truncate at a word
# boundary — a mid-word cut reads as a mangled question and gets ignored.
if not header:
    header = question.strip().split("\n")[0]
header = re.sub(r"^\s*\[[^\]]+\]\s*", "", header).strip()
if len(header) > 30:
    cut = header[:30]
    header = (cut[:cut.rfind(" ")] if " " in cut else cut).rstrip()

# Dedup on the QUESTION, not on the source: the same concern filed by two
# producers is one question for the human, while a revised question is a new one.
qhash = hashlib.sha256(question.encode()).hexdigest()[:12]
key = "ask_%s_%s" % (frm, qhash)
try:
    paged = json.load(open(paged_f))
    if not isinstance(paged, dict):
        paged = {}
except Exception:
    paged = {}
if key in paged:
    print("ask.sh: already filed (%s) — not duplicating" % key)
    raise SystemExit(0)

now = dt.datetime.now().astimezone()
ident = "%s-%s-%s" % (frm, qhash, now.strftime("%Y%m%dT%H%M%S"))
item = {
    "id": ident,
    "ts": now.isoformat(timespec="seconds"),
    "requester_loop": frm,
    "requester_pane": env.get("REPLY") or "",
    # Raw material. ASK rewrites it before the human sees it.
    "needs_authoring": True,
    "hard_blocker": hard,
    "raw": {
        "source": frm,
        "url": env.get("REF") or "",
        "research_hint": env.get("HINT") or "",
    },
    "header": header,
    "question": question,
    "options": options,
    "multiSelect": env["MULTI"] == "1",
}

path = os.path.join(queue, ident + ".json")
if dry:
    print("[dry-run] would write %s" % path)
    print(json.dumps(item, indent=2, ensure_ascii=False))
    raise SystemExit(0)

with open(path, "w") as f:
    json.dump(item, f, indent=2, ensure_ascii=False)
    f.write("\n")          # json.dump drops the trailing newline — always re-add
paged[key] = {"id": ident, "filed_at": now.isoformat(timespec="seconds")}
with open(paged_f, "w") as f:
    json.dump(paged, f, indent=2)
    f.write("\n")
print(path)
if hard:
    print("ask.sh: HARD BLOCKER — run `launch.sh ask` to deliver it now", file=sys.stderr)
PY
  local rc=$?
  rm -f "$opts_file"
  return $rc
}

cmd_depth() {
  python3 - "$HL_ASK_QUEUE" <<'PY'
import json, os, sys
d = sys.argv[1]; depth = 0; hard = 0
if os.path.isdir(d):
    for f in os.listdir(d):
        if not f.endswith(".json"):
            continue
        # Only WELL-FORMED items count. depth drives the spawn decision, so a
        # stray .json here must not be able to spawn a session on its own.
        try:
            it = json.load(open(os.path.join(d, f)))
        except Exception:
            continue
        if not isinstance(it, dict) or not it.get("id") or not it.get("question"):
            continue
        depth += 1
        if it.get("hard_blocker"):
            hard = 1
print(depth, hard)
PY
}

cmd_list() {
  python3 - "$HL_ASK_QUEUE" <<'PY'
import json, os, sys
d = sys.argv[1]
if not os.path.isdir(d):
    print("  (no queue)"); raise SystemExit
rows = sorted(f for f in os.listdir(d) if f.endswith(".json"))
if not rows:
    print("  (empty)"); raise SystemExit
shown = 0
for f in rows:
    try:
        it = json.load(open(os.path.join(d, f)))
    except Exception:
        print("  !! unreadable %s" % f); continue
    if not isinstance(it, dict) or not it.get("id") or not it.get("question"):
        continue
    shown += 1
    print("  %s[%s] %s" % ("HARD " if it.get("hard_blocker") else "",
                           it.get("requester_loop", "?"), it.get("header", "?")))
    print("        authored=%s  options=%d  id=%s"
          % ("no" if it.get("needs_authoring", True) else "yes",
             len(it.get("options", [])), it.get("id", "?")))
if not shown:
    print("  (empty)")
PY
}

cmd_answered() {
  python3 - "$HL_ASK_ANSWERED" <<'PY'
import json, os, sys
d = sys.argv[1]
if not os.path.isdir(d):
    print("  (none)"); raise SystemExit
rows = [f for f in sorted(os.listdir(d)) if f.endswith(".json")]
if not rows:
    print("  (none)"); raise SystemExit
for f in rows:
    try:
        it = json.load(open(os.path.join(d, f)))
        print("  %s -> %s  %s" % (it.get("id", "?"), it.get("answer", "?"),
                                  (it.get("notes") or "")[:60]))
    except Exception:
        print("  !! unreadable %s" % f)
PY
}

case "${1:-}" in
  enqueue)  shift; cmd_enqueue "$@" ;;
  list)     cmd_list ;;
  answered) cmd_answered ;;
  depth)    cmd_depth ;;
  ""|-h|--help|help) usage ;;
  *) usage; exit 1 ;;
esac
