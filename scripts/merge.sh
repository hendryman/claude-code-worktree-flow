#!/bin/bash
# merge.sh [--force] [--at <commit>] [--known-red <check>]... [--undoes]
#   From inside a worktree: push → PR → checks → merge (merge commit) → teardown.
#
#   --force              skip confirmation prompts (useful for automation; assistant will confirm first)
#   --at <commit>        merge only if the branch stands at this commit
#   --known-red <check>  this check may be red, if it is red on the base branch too. Repeatable.
#   --undoes             merge without asking for checks. Every commit must be an exact revert of one on the base branch.
#
# Exit codes: 0 merged; 2 refused or failed; 3 a check still runs; 4 a check is red; 5 merged, but the main checkout could
# not be updated. After 2, 3 and 4 the worktree and the branch are still there.

set -eu
trap 'exit 2' ERR

AT=""
UNDOES=0
KNOWN_RED=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --force) ;;
        --undoes) UNDOES=1 ;;
        --at|--known-red)
            [[ -n "${2:-}" ]] || { echo "ERROR: $1 needs a value" >&2; exit 2; }
            if [[ "$1" == "--at" ]]; then AT="$2"; else KNOWN_RED+=(--known-red "$2"); fi
            shift ;;
        *) echo "ERROR: merge.sh does not understand '$1'" >&2; exit 2 ;;
    esac
    shift
done

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
source "$SCRIPT_DIR/../lib/worktree-state.sh"
source "$SCRIPT_DIR/../lib/project-config.sh"

state_init
SLUG=$(state_slug_for_pwd)
[[ -z "$SLUG" ]] && { echo "ERROR: not inside a registered worktree" >&2; exit 2; }

ENTRY=$(state_get "$SLUG")
BRANCH=$(echo "$ENTRY" | jq -r '.branch')
ABS=$(echo "$ENTRY" | jq -r '.abs_path')
PORT=$(echo "$ENTRY" | jq -r '.port')
WT_REL=$(echo "$ENTRY" | jq -r '.path')

CONFIG=$(config_load)
BASE_BRANCH=$(echo "$CONFIG" | jq -r '.base_branch')
MERGE_STRATEGY=$(echo "$CONFIG" | jq -r '.merge_strategy')
DELETE_BRANCH=$(echo "$CONFIG" | jq -r '.delete_branch_on_merge')

cd "$ABS"

refuse() {
    printf '\n❌ %s\n' "$1" >&2
    echo "   Nothing was merged. Worktree and branch are still there: $ABS ($BRANCH)" >&2
    exit "${2:-2}"
}

# Whether a commit only undoes one that is on the base branch. The revert is made again and must give the same files;
# with anything added, or with a conflict solved by hand, the commit is a change like any other.
is_pure_revert() {
    local commit="$1" undone tree
    undone=$(git log -1 --format=%B "$commit" | sed -nE 's/^This reverts commit ([0-9a-f]{40}).*/\1/p' | head -1)
    [[ -n "$undone" ]] && git merge-base --is-ancestor "$undone" "origin/$BASE_BRANCH" || return 1
    tree=$(git merge-tree --write-tree --merge-base="$undone" "$commit^1" "$undone^1") || return 1
    [[ "$tree" == "$(git rev-parse "$commit^{tree}")" ]]
}

# Clear stale git lock files (any index.lock older than 1 minute is from a
# killed/abandoned operation — real git ops resolve their lock in seconds).
# Find recurses, so this covers MAIN/.git/index.lock AND every worktree's
# .git/worktrees/<slug>/index.lock in one pass. Safe — silent no-op if none.
MAIN_GITDIR=$(git rev-parse --git-common-dir)
find "$MAIN_GITDIR" -name "index.lock" -mmin +1 -delete 2>/dev/null || true

# Verify clean tree
if [[ -n "$(git status --porcelain)" ]]; then
    echo "ERROR: uncommitted changes in worktree. Run /wt-commit first." >&2
    exit 2
fi

HEAD_SHA=$(git rev-parse HEAD)
if [[ -n "$AT" && "$(git rev-parse --verify --quiet "$AT^{commit}")" != "$HEAD_SHA" ]]; then
    refuse "--at $AT: the branch stands at ${HEAD_SHA:0:7}."
fi

git fetch --quiet origin "+refs/heads/$BASE_BRANCH:refs/remotes/origin/$BASE_BRANCH" || refuse "$BASE_BRANCH could not be fetched from origin."

if [[ $UNDOES -eq 1 ]]; then
    COMMITS=$(git rev-list "origin/$BASE_BRANCH..$HEAD_SHA")
    [[ -n "$COMMITS" ]] || refuse "--undoes: there is nothing that is not on $BASE_BRANCH already."
    for commit in $COMMITS; do
        is_pure_revert "$commit" || refuse "--undoes: $(git log -1 --format='%h "%s"' "$commit") does not exactly undo a commit of $BASE_BRANCH."
    done
fi

bash "$SCRIPT_DIR/htaccess-restore.sh" "$ABS" || true

echo "Pushing $BRANCH..."
git push -u origin "$BRANCH" || refuse "The push failed."
REMOTE_SHA=$(git ls-remote origin "refs/heads/$BRANCH" | cut -f1)
[[ "$REMOTE_SHA" == "$HEAD_SHA" ]] || refuse "origin has ${REMOTE_SHA:0:7} on $BRANCH, the worktree stands at ${HEAD_SHA:0:7}."

# Find main repo root (for checkout after merge)
MAIN_ROOT=$(cd "$MAIN_GITDIR/.." && pwd)

# Create or fetch PR
open_pr() { gh pr list --head "$BRANCH" --state open --json number --jq '.[0].number // empty'; }
PR_NUMBER=$(open_pr) || refuse "GitHub did not say whether there is a pull request."
if [[ -z "$PR_NUMBER" ]]; then
    echo "Creating PR..."
    gh pr create --fill --base "$BASE_BRANCH" --head "$BRANCH" || refuse "The pull request could not be made."
    PR_NUMBER=$(open_pr) || true
    [[ -n "$PR_NUMBER" ]] || refuse "The pull request was made, but GitHub does not list it yet. Try again."
fi
echo "PR: #$PR_NUMBER"

# Waits until the PR has this state and our head: GitHub takes a moment to show a push or a merge.
pr_becomes() {
    local wait
    for wait in 1 1 2 2 0; do
        PR_STATE=$(cd "$MAIN_ROOT" && gh pr view "$PR_NUMBER" --json state,headRefOid --jq '"\(.state) \(.headRefOid)"' || echo "UNKNOWN")
        [[ "$PR_STATE" == "$1 $HEAD_SHA" ]] && return 0
        sleep "$wait"
    done
    return 1
}
pr_becomes OPEN || refuse "PR #$PR_NUMBER is not at ${HEAD_SHA:0:7} ($PR_STATE)."

if [[ $UNDOES -eq 0 ]]; then
    bash "$SCRIPT_DIR/checks.sh" "$HEAD_SHA" "$BASE_BRANCH" ${KNOWN_RED[@]+"${KNOWN_RED[@]}"} || {
        code=$?
        case $code in
            3) refuse "PR #$PR_NUMBER waits for its checks. Run this again when they are done." 3 ;;
            4) refuse "PR #$PR_NUMBER has red checks." 4 ;;
            *) refuse "The checks of PR #$PR_NUMBER are unknown." ;;
        esac
    }
fi

# The teardown deletes the worktree, and waiting for checks left time for new work in it.
[[ "$(git rev-parse HEAD)" == "$HEAD_SHA" && -z "$(git status --porcelain)" ]] || {
    git status --short >&2
    refuse "The worktree has changed since ${HEAD_SHA:0:7} was pushed."
}

# Merge
MERGE_FLAG=""
case "$MERGE_STRATEGY" in
    merge)  MERGE_FLAG="--merge" ;;
    squash) MERGE_FLAG="--squash" ;;
    rebase) MERGE_FLAG="--rebase" ;;
    *)      MERGE_FLAG="--merge" ;;
esac

# NOTE: We deliberately do NOT pass --delete-branch to `gh pr merge`. gh's
# bundled local-branch deletion races against the worktree (still checked out
# on this branch) and fails with "cannot delete branch X used by worktree at
# Y", which exits non-zero AFTER the PR is merged on the remote. We delete
# the local branch ourselves AFTER `git worktree remove` (below), then delete
# the remote branch ourselves at the very end (gated by config).
#
# Run gh pr merge from MAIN_ROOT, NOT from inside the worktree. gh's
# local-side post-merge step does `git checkout <base>`, which fails with
# "fatal: '$BASE_BRANCH' is already used by worktree at ..." when invoked
# from a worktree. Running from MAIN_ROOT means gh sees $BASE_BRANCH as
# already-active and skips the checkout swap entirely.
echo "Merging PR #$PR_NUMBER ($MERGE_STRATEGY)..."
merge_output=$(cd "$MAIN_ROOT" && gh pr merge "$PR_NUMBER" $MERGE_FLAG --match-head-commit "$HEAD_SHA" 2>&1) || true
echo "$merge_output" | tail -5

# gh's exit code is not enough. It fails after a merge that went through (e.g. when an API post-merge step races with the
# worktree), and it succeeds without a merge where the repo has a merge queue. What the PR says decides.
if ! pr_becomes MERGED; then
    echo "" >&2
    if [[ "$PR_STATE" == "UNKNOWN" ]]; then
        echo "❌ GitHub does not answer, so it is unknown whether PR #$PR_NUMBER was merged. Look there before anything else." >&2
    else
        echo "❌ PR #$PR_NUMBER is not merged (current state: ${PR_STATE%% *})." >&2
    fi
    echo "   Worktree preserved:  $ABS" >&2
    echo "   Branch preserved:    $BRANCH" >&2
    echo "   Apache still running (if started)." >&2
    echo "" >&2
    if echo "$merge_output" | grep -qiE "conflict|not mergeable|merge conflict|need rebase|behind"; then
        echo "   Cause: merge conflict / branch behind base." >&2
        echo "   Recovery:" >&2
        echo "     1. cd $ABS" >&2
        echo "     2. git pull --rebase origin $BASE_BRANCH" >&2
        echo "     3. Resolve conflicts, git add, git rebase --continue" >&2
        echo "     4. git push --force-with-lease" >&2
        echo "     5. Re-run: /wt-merge" >&2
    elif echo "$merge_output" | grep -qiE "checks|status|not ready|required|pending|review|queue"; then
        echo "   Cause: branch protection / required checks / pending review / merge queue." >&2
        echo "   Recovery: wait for required checks or required reviewers, then re-run /wt-merge." >&2
    elif echo "$merge_output" | grep -qiE "auth|token|credential|401|403"; then
        echo "   Cause: gh auth / GitHub credentials." >&2
        echo "   Recovery: run \`gh auth status\` and re-authenticate, then re-run /wt-merge." >&2
    else
        echo "   Cause unclear — see gh output above." >&2
        echo "   Recovery: investigate, fix, then re-run /wt-merge." >&2
    fi
    exit 2
fi

cd "$MAIN_ROOT"
MAIN_BRANCH=$(git symbolic-ref --short --quiet HEAD || echo "no branch")
MAIN_UPDATED=1
if [[ "$MAIN_BRANCH" == "$BASE_BRANCH" ]]; then
    echo "Updating main checkout..."
    git pull --ff-only origin "$BASE_BRANCH" || MAIN_UPDATED=0
else
    echo "The main checkout is on $MAIN_BRANCH: its files stay as they are, only the branch $BASE_BRANCH is updated."
    git fetch origin "$BASE_BRANCH:$BASE_BRANCH" || MAIN_UPDATED=0
fi

# Stop apache
bash "$SCRIPT_DIR/apache-stop.sh" "$SLUG" || true

# Remove worktree
echo "Removing worktree $WT_REL..."
git worktree remove --force "$WT_REL" 2>&1 | tail -3 || true
rm -rf "$WT_REL" 2>/dev/null || true

# Delete local branch (now unblocked — worktree was removed above).
if git show-ref --verify --quiet "refs/heads/$BRANCH"; then
    git branch -D "$BRANCH" 2>&1 | tail -1 || true
fi

# Delete remote branch (gated by config). Idempotent: GitHub's "auto-delete
# head branches" repo setting may have already deleted it, in which case
# `git push origin --delete` is a no-op that exits non-zero — tolerated.
if [[ "$DELETE_BRANCH" == "true" ]]; then
    git push origin --delete "$BRANCH" 2>&1 | tail -2 || true
fi

# Clear the merged slug from any session bucket before removing the feature.
state_clear_active_slug_everywhere "$SLUG" || true

# Remove from state
state_remove "$SLUG" || true

# Legacy marker cleanup (harmless no-op if already gone)
REPO_HASH=$(printf '%s' "$MAIN_ROOT" | md5 -q 2>/dev/null || printf '%s' "$MAIN_ROOT" | md5sum | cut -d' ' -f1)
rm -f "/tmp/claude-active-slug-$REPO_HASH"

echo ""
echo "═══════════════════════════════════════════"
echo "  Merged:   $SLUG → $BASE_BRANCH"
echo "  PR:       #$PR_NUMBER"
echo "  Port:     $PORT (freed)"
echo "═══════════════════════════════════════════"
if [[ $MAIN_UPDATED -eq 0 ]]; then
    echo "" >&2
    echo "⚠️  The merge is on GitHub, but $BASE_BRANCH in $MAIN_ROOT could not follow, for the reason git gives above." >&2
    if [[ "$MAIN_BRANCH" == "$BASE_BRANCH" ]]; then
        echo "   Commit or move away what is in the way, then: git -C $MAIN_ROOT pull --ff-only origin $BASE_BRANCH" >&2
    else
        echo "   It has commits of its own, or another worktree uses it. Then: git -C $MAIN_ROOT fetch origin $BASE_BRANCH:$BASE_BRANCH" >&2
    fi
    exit 5
fi
