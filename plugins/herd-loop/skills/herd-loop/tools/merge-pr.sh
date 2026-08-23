#!/usr/bin/env bash
# merge-pr.sh — leak-proof SHIP merge transaction.
#
# THIS IS NOT THE GATE. The real gate stays in the SHIP session judgment: checks
# green on the head SHA, no risky diff, the pass label present, not behind base.
# This script only makes the mechanical part atomic, binds it to the SHA that
# was actually gated, and guarantees a merged PR does not leak its remote branch.
#
# WHY IT EXISTS AT ALL: `gh pr merge --delete-branch` deletes the LOCAL branch
# first. A loop task worktree pins that branch, so gh errors out BEFORE the
# remote delete — and every merge leaks a dead remote branch. Doing the two
# steps in the right order, with the right authority, is the whole job.
#
# Usage:
#   merge-pr.sh <PR#> [--no-claim] [--dry-run]
#   merge-pr.sh --cleanup-only <PR#>
#
# Exit codes:
#   0 ok
#   2 precondition failed BEFORE the merge (nothing happened)
#   3 merge did not land (PR state was not MERGED afterwards)
#   4 the merge STANDS but cleanup failed — never retry the merge on a 4
#
# Safety constraints:
#   - Never delete local branches; loop worktrees may pin them.
#   - Never force-push. The only push here is `git push origin --delete`.
#   - NEVER use branch ancestry as delete authority after a rebase merge: a
#     rebase-merge rewrites the commits, so `git branch --merged` reports the
#     branch as unmerged and ancestry says "do not delete" about a branch that
#     definitely merged. The authority is the PR own state == MERGED.
#
# TROUBLESHOOTING: `gh pr merge` returns 502 (exit 3)
#
#   Symptom: a gateway error page, then "Merge already in progress" on the next
#   attempt. GitHub accepted the merge, started a server-side job, and the
#   gateway timed out before it finished. The lock expires on its own and
#   nothing half-merges.
#
#   THE REMEDY IS TO WAIT ~4 MINUTES AND RETRY. Nothing else. Things that look
#   like fixes and are NOT: rebasing to zero-behind (still 502s), opening a twin
#   PR with the same commit (also 502s, then merges later on a plain retry),
#   blaming an outage (other PRs merge fine during the window).
#
#   Do NOT: merge locally and push to the base branch (bypasses the gate), close
#   and reopen the PR, push an empty commit to change the head SHA (that
#   invalidates the CI you gated on), or switch merge method.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/config.sh"

PR_NUMBER=""; CLAIM=true; DRY_RUN=false; CLEANUP_ONLY=false; CLAIM_ADDED=false
STALE_CLAIM_HOURS="${STALE_CLAIM_HOURS:-3}"

usage() {
  cat <<'USAGE'
Usage:
  merge-pr.sh <PR#> [--no-claim] [--dry-run]
  merge-pr.sh --cleanup-only <PR#>
USAGE
}

say()  { echo "merge-pr: $*"; }
warn() { echo "merge-pr: $*" >&2; }

# On any precondition failure, drop a claim WE added. Leaving it behind marks
# the PR as owned by a transaction that never happened, and the next session
# then treats a mergeable PR as somebody else in-flight work.
release_claim_if_ours() {
  if [[ "$CLAIM_ADDED" == true ]]; then
    gh pr edit "$PR_NUMBER" --remove-label "$HL_LABEL_CLAIM" >/dev/null 2>&1 || \
      warn "could not remove the $HL_LABEL_CLAIM label — remove it by hand before retrying"
    CLAIM_ADDED=false
  fi
}

fail_precondition() { warn "$*"; release_claim_if_ours; exit 2; }

while (( $# )); do
  case "$1" in
    --no-claim)     CLAIM=false; shift ;;
    --dry-run)      DRY_RUN=true; shift ;;
    --cleanup-only) CLEANUP_ONLY=true; shift ;;
    -h|--help)      usage; exit 0 ;;
    [0-9]*)         PR_NUMBER="$1"; shift ;;
    *)              usage; exit 2 ;;
  esac
done
[[ -n "$PR_NUMBER" ]] || { usage; exit 2; }
command -v gh >/dev/null || fail_precondition "gh CLI not on PATH"

read_pr() {
  gh pr view "$PR_NUMBER" --json state,isDraft,headRefName,headRefOid,labels,mergeable \
    --jq '[.state, (.isDraft|tostring), .headRefName, .headRefOid, ([.labels[].name]|join(",")), .mergeable] | @tsv' 2>/dev/null
}

PR_ROW="$(read_pr)" || fail_precondition "cannot read PR #$PR_NUMBER"
[[ -n "$PR_ROW" ]] || fail_precondition "cannot read PR #$PR_NUMBER"
IFS=$'\t' read -r PR_STATE PR_IS_DRAFT HEAD_REF_NAME HEAD_REF_OID LABELS MERGEABLE <<< "$PR_ROW"

# ------------------------------------------------------------------ cleanup
# Delete the remote branch and clear the transaction labels. Split out because
# a merge that succeeded server-side but timed out client-side leaves exactly
# this half undone, and it must be finishable without re-attempting the merge.
do_cleanup() {
  local rc=0
  if [[ "$PR_STATE" != "MERGED" ]]; then
    warn "PR #$PR_NUMBER is $PR_STATE, not MERGED — refusing to delete its branch"
    return 4
  fi
  if [[ -n "$HEAD_REF_NAME" ]]; then
    if git ls-remote --exit-code --heads origin "$HEAD_REF_NAME" >/dev/null 2>&1; then
      if $DRY_RUN; then
        say "[dry-run] would: git push origin --delete $HEAD_REF_NAME"
      elif git push origin --delete "$HEAD_REF_NAME" >/dev/null 2>&1; then
        say "deleted remote branch $HEAD_REF_NAME"
      else
        warn "could not delete remote branch $HEAD_REF_NAME"
        rc=4
      fi
    else
      say "remote branch $HEAD_REF_NAME already gone"
    fi
  fi
  local l
  for l in "$HL_LABEL_CLAIM" "$HL_LABEL_PASS"; do
    case ",$LABELS," in
      *",$l,"*)
        if $DRY_RUN; then
          say "[dry-run] would remove label $l"
        else
          gh pr edit "$PR_NUMBER" --remove-label "$l" >/dev/null 2>&1 || { warn "could not remove label $l"; rc=4; }
        fi
        ;;
    esac
  done
  return $rc
}

if $CLEANUP_ONLY; then
  do_cleanup; exit $?
fi

# ------------------------------------------------------------------ preconditions
[[ "$PR_STATE" == "OPEN" ]] || fail_precondition "PR #$PR_NUMBER is $PR_STATE, not OPEN"
[[ "$PR_IS_DRAFT" == "false" ]] || fail_precondition "PR #$PR_NUMBER is a draft"
case ",$LABELS," in
  *",$HL_LABEL_HOLD,"*)  fail_precondition "PR #$PR_NUMBER carries $HL_LABEL_HOLD" ;;
  *",$HL_LABEL_HUMAN,"*) fail_precondition "PR #$PR_NUMBER carries $HL_LABEL_HUMAN" ;;
esac
[[ -n "$HEAD_REF_OID" ]] || fail_precondition "could not resolve the head SHA of PR #$PR_NUMBER"

# --- claim ----------------------------------------------------------------
# The claim is what stops two SHIP sessions merging the same PR. A claim from a
# session that died would block the PR forever, so a claim older than
# STALE_CLAIM_HOURS is reclaimable — the transaction is short, and a claim that
# old is evidence of a dead session, not of work in flight.
if $CLAIM; then
  case ",$LABELS," in
    *",$HL_LABEL_CLAIM,"*)
      claimed_at="$(gh pr view "$PR_NUMBER" --json timelineItems \
        --jq '[.timelineItems[]? | select(.label.name=="'"$HL_LABEL_CLAIM"'") | .createdAt] | last' 2>/dev/null || true)"
      stale=0
      if [[ -n "$claimed_at" && "$claimed_at" != "null" ]]; then
        stale="$(CLAIMED="$claimed_at" HOURS="$STALE_CLAIM_HOURS" python3 -c "
import datetime as dt, os
try:
    t = dt.datetime.fromisoformat(os.environ['CLAIMED'].replace('Z', '+00:00'))
    age = (dt.datetime.now(dt.timezone.utc) - t).total_seconds() / 3600
    print(1 if age > float(os.environ['HOURS']) else 0)
except Exception:
    print(0)" 2>/dev/null || echo 0)"
      fi
      if [[ "$stale" == "1" ]]; then
        say "reclaiming a stale $HL_LABEL_CLAIM (older than ${STALE_CLAIM_HOURS}h — the claiming session is gone)"
      else
        fail_precondition "PR #$PR_NUMBER is already claimed ($HL_LABEL_CLAIM) by a live transaction"
      fi
      ;;
    *)
      if $DRY_RUN; then
        say "[dry-run] would add label $HL_LABEL_CLAIM"
      else
        gh pr edit "$PR_NUMBER" --add-label "$HL_LABEL_CLAIM" >/dev/null 2>&1 || \
          fail_precondition "could not claim PR #$PR_NUMBER"
        CLAIM_ADDED=true
      fi
      ;;
  esac
fi

# ------------------------------------------------------------------ merge
if $DRY_RUN; then
  say "[dry-run] plan for PR #$PR_NUMBER"
  say "  head:   $HEAD_REF_NAME @ $HEAD_REF_OID"
  say "  labels: $LABELS"
  say "  would:  gh pr merge $PR_NUMBER --rebase --match-head-commit $HEAD_REF_OID"
  say "  then:   git push origin --delete $HEAD_REF_NAME"
  say "  then:   remove $HL_LABEL_CLAIM and $HL_LABEL_PASS"
  exit 0
fi

# --match-head-commit binds the merge to the EXACT SHA that was gated. Without
# it, a push landing between the gate and the merge would ship code nothing
# reviewed — the window is small and the failure is silent, which is the worst
# combination.
say "merging PR #$PR_NUMBER (rebase, pinned to $HEAD_REF_OID)"
if ! gh pr merge "$PR_NUMBER" --rebase --match-head-commit "$HEAD_REF_OID" >/dev/null 2>&1; then
  warn "gh pr merge did not report success — verifying the PR state before deciding"
fi

# Do not trust the exit code: the 502 case above returns failure for a merge
# that landed. Re-read the state and let THAT decide.
sleep 3
PR_ROW="$(read_pr)" || true
IFS=$'\t' read -r PR_STATE PR_IS_DRAFT HEAD_REF_NAME HEAD_REF_OID LABELS MERGEABLE <<< "${PR_ROW:-}"

if [[ "$PR_STATE" != "MERGED" ]]; then
  warn "PR #$PR_NUMBER is $PR_STATE after the merge attempt — NOT merged"
  warn "if you saw a 502: wait ~4 minutes and run this again. Do not merge locally."
  release_claim_if_ours
  exit 3
fi

say "PR #$PR_NUMBER is MERGED"
do_cleanup
rc=$?
if (( rc == 0 )); then
  say "transaction complete"
else
  warn "THE MERGE STANDS but cleanup failed — do not retry the merge; finish with: merge-pr.sh --cleanup-only $PR_NUMBER"
fi
exit $rc
