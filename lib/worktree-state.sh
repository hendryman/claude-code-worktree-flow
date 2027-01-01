#!/bin/bash
# worktree-state.sh — helpers for .worktrees/state.json
#
# Source this from slash-command scripts:
#   source "$(git rev-parse --show-toplevel)/.claude/lib/worktree-state.sh"
#
# All functions assume caller is in a git repo (main checkout or a worktree).

set -eu

_state_repo_root() {
    # Resolve to the MAIN checkout root (not worktree root)
    local common_dir
    common_dir=$(git rev-parse --git-common-dir)
    # common-dir is <repo>/.git; parent is the repo root
    (cd "$common_dir/.." && pwd)
}

state_file() {
    echo "$(_state_repo_root)/.worktrees/state.json"
}

# Runs a command while no other process changes state.json. Without it, two that read the file at the same time each write
# back their own copy, and one of the changes is lost. The kernel holds the lock, so a killed process leaves none behind.
# Usage: state_locked <command> [<argument>...]
state_locked() {
    if [[ -n "${_STATE_LOCKED:-}" ]]; then
        "$@"
        return
    fi
    {
        perl -MFcntl=:flock -e 'open(STATE, ">&=9") && flock(STATE, LOCK_EX) or die "ERROR: state.json.lock: $!\n"' \
            && _STATE_LOCKED=1 "$@"
    } 9>"$(state_file).lock"
}

# Usage: _state_edit [<jq option>...] <jq filter>
_state_edit() {
    state_locked _state_rewrite "$@"
}

_state_rewrite() {
    local f tmp
    f=$(state_file)
    tmp="${f}.tmp.$$"
    jq "$@" "$f" > "$tmp" && mv "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}

_state_create() {
    [[ -f "$1" ]] && return 0
    cat > "$1.tmp.$$" << 'EOF'
{
  "features": {},
  "port_range": [8100, 8199],
  "schema_version": 1
}
EOF
    mv "$1.tmp.$$" "$1"
}

state_init() {
    local f
    f=$(state_file)
    mkdir -p "$(dirname "$f")"
    [[ -f "$f" ]] || state_locked _state_create "$f"
    # Dropbox ignore flag (idempotent)
    xattr -w com.dropbox.ignored 1 "$(_state_repo_root)/.worktrees" 2>/dev/null || true
}

# Deterministic "preferred" port for a path. Kept for backwards-compat with
# tools that only know the path. Paths sharing a long prefix (all worktrees
# do, under .worktrees/<slug>) collide heavily under `cksum % 100` because
# CRC-32 is near-periodic in the low bits for same-prefix inputs. Callers
# that have a slug handy should use state_allocate_port() instead, which
# probes for a free slot in state.json.
# Usage: state_port_for_path <absolute-path>
state_port_for_path() {
    local path="$1"
    local c
    c=$(echo "$path" | cksum | cut -d' ' -f1)
    echo $((8100 + c % 100))
}

# Collision-aware port allocator. Seeds with the deterministic hash of
# <abs_path>, then linearly probes within [8100, 8199] skipping ports already
# owned by a DIFFERENT feature in state.json. Idempotent: calling twice for
# the same slug returns the same port (because the allocator excludes the
# caller's own entry from the "used" set).
#
# Usage: state_allocate_port <abs_path> <slug>
# Prints the port on stdout. Exits non-zero if range is exhausted.
state_allocate_port() {
    local path="$1" slug="$2"
    local start=8100 end=8199 span c preferred p tries used
    span=$((end - start + 1))
    c=$(echo "$path" | cksum | cut -d' ' -f1)
    preferred=$((start + c % span))

    used=$(jq -r --arg s "$slug" \
        '.features | to_entries[]
         | select(.key != $s)
         | select(.value.status == "active")
         | .value.port' \
        "$(state_file)" 2>/dev/null || true)

    for tries in $(seq 0 $((span - 1))); do
        p=$(( (preferred - start + tries) % span + start ))
        if ! grep -Fxq "$p" <<< "$used"; then
            echo "$p"
            return 0
        fi
    done

    echo "ERROR: port range [$start-$end] exhausted" >&2
    return 1
}

# Return the slug (if any) whose state entry claims <port> AND whose apache
# is currently alive, excluding <self_slug>. Empty if none.
# Usage: state_port_owner <port> [<self_slug>]
state_port_owner() {
    local port="$1" self="${2:-}"
    jq -r --arg p "$port" --arg self "$self" '
        .features | to_entries[]
        | select(.key != $self)
        | select(.value.port == ($p | tonumber))
        | select(.value.apache_pid != null)
        | .key
    ' "$(state_file)" 2>/dev/null | while read -r other_slug; do
        local other_pid
        other_pid=$(jq -r --arg s "$other_slug" '.features[$s].apache_pid // empty' "$(state_file)")
        if [[ -n "$other_pid" ]] && kill -0 "$other_pid" 2>/dev/null; then
            echo "$other_slug"
            return 0
        fi
    done
}

# Get a feature entry as JSON. Returns empty if not found.
# Usage: state_get <slug>
state_get() {
    local slug="$1"
    jq -r --arg s "$slug" '.features[$s] // empty' "$(state_file)"
}

# Check if feature exists. Usage: state_has <slug>
state_has() {
    local slug="$1"
    local r
    r=$(jq -r --arg s "$slug" '.features | has($s)' "$(state_file)")
    [[ "$r" == "true" ]]
}

# Put/update a feature. Pass JSON as $2.
# Usage: state_put <slug> '{"branch":"...","path":"..."}'
state_put() {
    _state_edit --arg s "$1" --argjson v "$2" '.features[$s] = $v'
}

# Remove a feature entry.
state_remove() {
    _state_edit --arg s "$1" 'del(.features[$s])'
}

# Update a single field on a feature.
# Usage: state_set <slug> <field> <value-as-json>
state_set() {
    _state_edit --arg s "$1" --arg k "$2" --argjson v "$3" '.features[$s][$k] = $v'
}

# List feature slugs (one per line).
state_slugs() {
    jq -r '.features | keys[]' "$(state_file)" 2>/dev/null || true
}

# Resolve slug from current $PWD. Empty if not inside any registered worktree.
state_slug_for_pwd() {
    local here
    here=$(pwd -P)
    jq -r --arg p "$here" '
        .features | to_entries[]
        | (.value.abs_path) as $a
        | select($p == $a or ($p | startswith($a + "/")))
        | .key
    ' "$(state_file)" 2>/dev/null | head -1
}

# Is a PID alive? Returns 0/1.
state_pid_alive() {
    local pid="$1"
    [[ -n "$pid" && "$pid" != "null" ]] && kill -0 "$pid" 2>/dev/null
}

# Reconcile apache_running flag for all features (mutates state).
state_reconcile_apache() {
    local slug pid f tmp
    f=$(state_file)
    for slug in $(state_slugs); do
        pid=$(jq -r --arg s "$slug" '.features[$s].apache_pid // empty' "$f")
        if state_pid_alive "$pid"; then
            state_set "$slug" "apache_running" "true"
        else
            state_set "$slug" "apache_running" "false"
        fi
    done
}

# ─── Per-session active-slug (worktree pointer scoped to terminal pane) ──
# state.json grows a top-level `sessions` map, keyed by TERM_SESSION_ID
# (iTerm's per-pane UUID — stable across tool invocations within one Claude
# session). Replaces the old /tmp/claude-active-slug-<repo-hash> marker,
# which was shared across ALL sessions on the repo and leaked stale values
# whenever two sessions ran concurrently or one merged via GitHub's web UI.
#
# Entry shape:
#   .sessions["<tsid>"] = { "active_slug": "<slug>", "last_seen": "<iso>" }
#
# When Claude Code exports CLAUDE_CODE_SESSION_ID, the same pointer is also
# written under "claude:<session-id>". The pane key survives /clear; the
# Claude key survives /resume in another pane. The guards read both.
#
# Each session writes only its own bucket. Reconciliation prunes buckets
# whose `last_seen` is older than 7 days or whose active_slug points at a
# stale/removed feature.

state_tsid() {
    # Prefer iTerm's stable per-pane UUID, fall back to generic TERM_SESSION_ID,
    # finally a literal "_default" bucket for one-off shells that set neither.
    local id="${ITERM_SESSION_ID:-${TERM_SESSION_ID:-}}"
    printf '%s' "${id:-_default}"
}

# The file that records "Use <base>" for one repo and one Claude session. It has no expiry: the answer holds until
# the session moves to a worktree of the repo. Agents send their parent's session id, so it covers them too.
# Prints nothing without a session id.
# Usage: base_ok_marker <repo_root> <claude_session_id>
base_ok_marker() {
    local id="${2//[^A-Za-z0-9._-]/}" hash
    [[ -z "$id" ]] && return 0
    hash=$(printf '%s' "$1" | md5 -q 2>/dev/null || printf '%s' "$1" | md5sum | cut -d' ' -f1)
    printf '/tmp/claude-wtf-base-ok-%s-%s' "$hash" "$id"
}

state_set_active_slug() {
    # Writes ONE pointer:
    #   .sessions[$tsid] — per-Claude-session, scoped to this iTerm pane
    #
    # The pointer is cleared on every SessionStart:startup, so a fresh
    # Claude session always begins with a blank worktree pointer. The
    # "current worktree" is a session property, NOT repo-level persistent
    # state. There is intentionally no repo-wide fallback — that would
    # leak an old session's worktree pointer into a new session.
    local slug="$1" f ts tsid cid=""
    tsid=$(state_tsid)
    f=$(state_file)
    if [[ -n "${CLAUDE_CODE_SESSION_ID:-}" ]]; then
        cid="claude:$CLAUDE_CODE_SESSION_ID"
        rm -f "$(base_ok_marker "${f%/.worktrees/state.json}" "$CLAUDE_CODE_SESSION_ID")"
    fi
    ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    _state_edit --arg tsid "$tsid" --arg cid "$cid" --arg s "$slug" --arg t "$ts" '
        (.sessions //= {})
        | .sessions[$tsid] = {active_slug: $s, last_seen: $t}
        | if $cid != "" then .sessions[$cid] = {active_slug: $s, last_seen: $t} else . end
        | del(.current_active_slug)
    '
}

# The worktree a Claude session works in, for the repo that owns <state_file>.
# Prints "<slug>\t<abs_path>", or nothing. Claude session ids are tried first.
# The pane key is skipped when it is "_default" and an id is known: every
# session outside iTerm/Terminal shares that bucket, so it would hand one
# session another session's worktree.
# Usage: state_session_worktree <state_file> [<claude_session_id>...]
state_session_worktree() {
    local f="$1" keys="" id key hit tsid
    shift
    [[ -f "$f" ]] || return 0
    for id in "$@"; do
        if [[ -n "$id" ]]; then
            keys="$keys claude:$id"
        fi
    done
    tsid=$(state_tsid)
    if [[ "$tsid" != "_default" || -z "$keys" ]]; then
        keys="$keys $tsid"
    fi
    for key in $keys; do
        hit=$(jq -r --arg k "$key" '
            (.sessions[$k].active_slug // empty) as $s
            | .features[$s] // empty
            | select((.status // "active") == "active")
            | "\($s)\t\(.abs_path)"
        ' "$f" 2>/dev/null || true)
        if [[ -n "$hit" && -d "${hit#*$'\t'}" ]]; then
            printf '%s\n' "$hit"
            return 0
        fi
    done
    return 0
}

state_touch_session() {
    # Update last_seen without changing active_slug (called from statusline).
    local ts tsid
    tsid=$(state_tsid)
    [[ "$tsid" == "_default" ]] && return 0
    [[ -f "$(state_file)" ]] || return 0
    ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    _state_edit --arg tsid "$tsid" --arg t "$ts" '
        if (.sessions[$tsid] // null) != null
        then .sessions[$tsid].last_seen = $t
        else .
        end
    ' || true
}

state_clear_active_slug() {
    _state_edit --arg tsid "$(state_tsid)" 'if .sessions then del(.sessions[$tsid]) else . end'
}

state_get_active_slug() {
    local tsid
    tsid=$(state_tsid)
    jq -r --arg tsid "$tsid" '.sessions[$tsid].active_slug // empty' \
        "$(state_file)" 2>/dev/null || true
}

# Clear this-session's bucket IF it points at the given slug. Used by merge
# and abandon so a session doesn't stomp on another session's pointer.
state_clear_active_slug_if() {
    local want="$1" current
    current=$(state_get_active_slug)
    [[ "$current" == "$want" ]] && state_clear_active_slug
}

# Also clear ANY session whose active_slug is the given slug — used by merge
# / abandon so the removed feature doesn't linger as a pointer in any
# session's bucket (including sessions that aren't running anymore). Also
# strips any legacy repo-wide current_active_slug pointer that pre-dates
# strict per-session scoping.
state_clear_active_slug_everywhere() {
    _state_edit --arg s "$1" '
        (if .sessions then
            .sessions |= with_entries(
                select(.value.active_slug != $s)
            )
        else . end)
        | del(.current_active_slug)
    '
}

# Walk features. Verify abs_path + git worktree registration. Mark missing
# ones as status=stale. GC session buckets older than 7 days. Clear any
# session's active_slug pointing at a stale/missing feature. Idempotent.
state_reconcile_features() {
    local slug abs repo_root f worktree_paths cutoff
    f=$(state_file)
    repo_root=$(_state_repo_root)
    worktree_paths=$(cd "$repo_root" && git worktree list --porcelain 2>/dev/null \
        | awk '/^worktree / { print substr($0, 10) }' || true)

    for slug in $(state_slugs); do
        abs=$(jq -r --arg s "$slug" '.features[$s].abs_path' "$f")
        if [[ ! -d "$abs" ]] || ! grep -Fxq "$abs" <<< "$worktree_paths"; then
            state_set "$slug" "status" '"stale"'
        fi
    done

    # 7-day cutoff for session buckets
    cutoff=$(date -u -v-7d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '7 days ago' +%Y-%m-%dT%H:%M:%SZ)

    _state_edit --arg cutoff "$cutoff" '
        (if .sessions then
            .features as $feats
            | .sessions |= with_entries(
                # Keep the bucket only if: last_seen is recent AND the slug
                # refers to an active feature.
                select(
                    (.value.last_seen // "1970-01-01") > $cutoff
                    and ($feats[.value.active_slug].status // "") == "active"
                )
            )
        else . end)
        # Strip any legacy repo-wide pointer; the active slug is strictly a
        # per-Claude-session property now.
        | del(.current_active_slug)
    '
}
