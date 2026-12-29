#!/bin/bash
# branch-guard.sh — PreToolUse hook for Edit|Write|MultiEdit|NotebookEdit|Bash.
#
# Gates changes to the MAIN checkout of a repo that is on its base branch
# (config_base_branch: "main", or "master" where only that exists):
#   • files that an edit tool writes
#   • files that a shell command writes, as far as lib/shell_writes.py can tell
#   • `git commit`, which catches what the shell reader cannot see (scripts,
#     generators, subagents)
#
# Lets the change through when:
#   • the target is not in a git repo, is inside a worktree, or the repo is on
#     another branch
#   • the target is a meta file (.claude/**, CLAUDE.md, .gitignore, README.md,
#     ~/.claude/**); a commit passes when nothing else is changed
#   • the target is gitignored, so it can never land in a commit on <base>
#   • the user chose "Use <base>" for this repo in this Claude session
#     (/tmp/claude-wtf-base-ok-<repo-hash>-<session-id>, no expiry)
#   • the escape marker /tmp/claude-wtf-plan-exec-ok-<repo-hash> is fresh
#     (<5 min), for any session
#
# Otherwise it denies:
#   • session already works in a worktree of this repo → the reason names the
#     same file inside that worktree. No question.
#   • no worktree of this repo yet → the reason tells the assistant to ASK
#     worktree-vs-base via AskUserQuestion. Each repo is asked on its own.
#
# Reads Claude Code's tool_use JSON on stdin.

set -eu

INPUT=$(cat 2>/dev/null || echo '{}')
TOOL_NAME=$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null || echo "")
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null || echo "")
PLUGIN_ROOT=$(cd "$(dirname "$0")/.." && pwd)

# shellcheck source=../lib/worktree-state.sh
source "$PLUGIN_ROOT/lib/worktree-state.sh"
# shellcheck source=../lib/project-config.sh
source "$PLUGIN_ROOT/lib/project-config.sh"

COMMAND=""

deny() {
    jq -n --arg reason "$1" '{
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: $reason
      }
    }'
    exit 0
}

md5_of() {
    if command -v md5 >/dev/null 2>&1; then
        printf '%s' "$1" | md5 -q
    else
        printf '%s' "$1" | md5sum | cut -d' ' -f1
    fi
}

# Meta files stay frictionless.
# Sketches/drafts are documented exploration space (animation-template-sketches.md).
is_meta() {
    case "$1" in
        "$HOME/.claude/"*) return 0 ;;
        */\.claude/*|*/\.worktrees/*|*/CLAUDE.md|*/\.gitignore|*/README.md) return 0 ;;
        */edit/animations/sketch-*/*) return 0 ;;
        */edit/animations/drafts/*) return 0 ;;
    esac
    return 1
}

# Sets REPO_ROOT and BASE_BRANCH when <dir> is in a main checkout on its base branch.
on_base() {
    local common_dir git_dir
    REPO_ROOT=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || return 1
    common_dir=$(cd "$REPO_ROOT" && cd "$(git rev-parse --git-common-dir)" 2>/dev/null && pwd) || return 1
    git_dir=$(cd "$REPO_ROOT" && cd "$(git rev-parse --git-dir)" 2>/dev/null && pwd) || return 1
    [[ "$common_dir" == "$git_dir" ]] || return 1
    BASE_BRANCH=$(config_base_branch "$REPO_ROOT")
    [[ "$(git -C "$REPO_ROOT" symbolic-ref --short HEAD 2>/dev/null)" == "$BASE_BRANCH" ]]
}

# The user already chose the base branch for REPO_ROOT. Sets BASE_OK and ESCAPE.
base_chosen() {
    local age
    ESCAPE="/tmp/claude-wtf-plan-exec-ok-$(md5_of "$REPO_ROOT")"
    BASE_OK=$(base_ok_marker "$REPO_ROOT" "$SESSION_ID")
    if [[ -n "$BASE_OK" ]]; then
        # Touched on use, so that macOS does not clear it from /tmp as unused.
        if [[ -f "$BASE_OK" ]]; then
            touch "$BASE_OK"
            return 0
        fi
        # The command that records the answer may go on with the change.
        [[ "$COMMAND" == *"touch $BASE_OK"* ]] && return 0
    fi
    [[ -f "$ESCAPE" ]] || return 1
    age=$(( $(date +%s) - $(stat -f %m "$ESCAPE" 2>/dev/null || stat -c %Y "$ESCAPE" 2>/dev/null || echo 0) ))
    [[ $age -lt 300 ]] && return 0
    rm -f "$ESCAPE"
    return 1
}

# Usage: refuse <path in repo, or empty for a commit>
refuse() {
    local rel="$1" session_wt slug wt_abs repo_name use_base use_note retry="retry this edit" moved=""
    [[ -n "$COMMAND" ]] && retry="run the command again"

    session_wt=$(state_session_worktree "$REPO_ROOT/.worktrees/state.json" "$SESSION_ID" "${CLAUDE_CODE_SESSION_ID:-}")
    if [[ -n "$session_wt" ]]; then
        slug=${session_wt%%$'\t'*}
        wt_abs=${session_wt#*$'\t'}
        if [[ -z "$rel" ]]; then
            deny "This session already works in worktree \`$slug\` of this repo. Do not ask
Worktree vs $BASE_BRANCH. Commit there: $wt_abs/"
        fi
        deny "This session already works in worktree \`$slug\` of this repo. Do not ask
Worktree vs $BASE_BRANCH. Make this change in the worktree copy instead:

  $wt_abs/$rel

Read that file first (it can differ from the main checkout), then retry there.
All further edits in this repo go under $wt_abs/."
    fi

    repo_name=$(basename "$REPO_ROOT")
    use_base="touch ${BASE_OK:-$ESCAPE}"
    [[ -n "$BASE_OK" ]] && use_note="It holds for this repo as long as this session, its agents included." || use_note="It holds for 5 minutes."
    [[ -z "$rel" ]] && moved="
The changes are already in the main checkout: move only the files this session
changed into the new worktree, put those files back in the main checkout, and
commit in the worktree. Other changes there can belong to another session."

    # Reason text inlines the AskUserQuestion phrasing contract so the plugin does
    # not depend on user-installed rule files.
    deny "On $BASE_BRANCH in main checkout of $repo_name. INVOKE AskUserQuestion NOW with this ONE
question (no prose, no paraphrase). It is the only worktree question: never ask a
separate slug question, before or after it.

  header   = \"Worktree\"
  question = \"Worktree slug for \`$repo_name\`, or stay on \`$BASE_BRANCH\`?\"
  options  = [   (exactly these two, in this order)
    \"Use $BASE_BRANCH\" — proceed directly on the main checkout.
    \"<slug>\"     — a short 2-4 word kebab-case slug YOU derive from the feature
                   intent; its description says what the worktree is for.
  ]

The built-in free-text field of the question is where the user types their own slug.
Do not add a \"Let me type one\" or a plan-filename option.

On \"Use $BASE_BRANCH\" (or \"$BASE_BRANCH\" typed in the field): $use_base
then $retry. $use_note

On a slug, suggested or typed (normalize to lowercase kebab-case), run:
  (cd \"$REPO_ROOT\" && bash \"$PLUGIN_ROOT/scripts/feature-create.sh\" <slug>)
  (cd \"$REPO_ROOT\" && bash \"$PLUGIN_ROOT/scripts/apache-start.sh\" <slug>)
A typed slug that names an existing worktree resumes it.
$moved
All subsequent changes to this repo, by an edit tool or by the shell, MUST target
absolute paths under $REPO_ROOT/.worktrees/<slug>/... The gate does not ask again
for this repo while the session works in that worktree.

Only the user answers this question. Do not touch the marker without that answer,
and do not change the file in another way to get around the gate. A subagent
cannot ask: it stops and reports this back."
}

guard_write() {
    local path="$1" dir rel
    is_meta "$path" && return 0
    # The folder of a new file may not exist yet.
    dir=$(dirname "$path")
    while [[ ! -d "$dir" ]]; do dir=$(dirname "$dir"); done
    on_base "$dir" || return 0
    rel="${path#"$dir"/}"
    git -C "$dir" check-ignore -q -- "$rel" 2>/dev/null && return 0
    base_chosen && return 0
    refuse "$(git -C "$dir" rev-parse --show-prefix)$rel"
}

guard_commit() {
    local file
    [[ -d "$1" ]] && on_base "$1" || return 0
    base_chosen && return 0
    while IFS= read -r -d '' file; do
        is_meta "$REPO_ROOT/${file:3}" || refuse ""
    done < <(git -C "$REPO_ROOT" status --porcelain -z --no-renames 2>/dev/null)
}

case "$TOOL_NAME" in
    Edit|Write|MultiEdit|NotebookEdit)
        FILE_PATH=$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty' 2>/dev/null || echo "")
        [[ -z "$FILE_PATH" ]] || guard_write "$FILE_PATH"
        ;;
    Bash)
        COMMAND=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null || echo "")
        PYTHON=/usr/bin/python3
        [[ -x "$PYTHON" ]] || PYTHON=python3
        while IFS=$'\t' read -r kind path; do
            case "$kind" in
                write)  guard_write "$path" ;;
                commit) guard_commit "$path" ;;
            esac
        done < <(printf '%s' "$INPUT" | "$PYTHON" -I "$PLUGIN_ROOT/lib/shell_writes.py")
        ;;
esac
exit 0
