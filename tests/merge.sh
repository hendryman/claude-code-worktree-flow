#!/bin/bash
# Exercises merge.sh against throwaway repos, with a bare repo as origin and a stand-in for gh.
# Usage: tests/merge.sh [<plugin-root>] [<bash-binary>]   (defaults: this repo, bash)
set -u
PLUGIN=$(cd "${1:-$(dirname "$0")/..}" && pwd); SH="${2:-bash}"
T=$(mktemp -d "${TMPDIR:-/tmp}/wtf-merge.XXXXXX"); T=$(cd "$T" && pwd -P)
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  PASS $1"; }
bad() { fail=$((fail+1)); echo "  FAIL $1"; echo "$2" | sed 's/^/       /' | head -12; }

unset TERM_SESSION_ID ITERM_SESSION_ID CLAUDE_CODE_SESSION_ID
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
export WTF_CHECKS_WAIT=0

mkdir "$T/bin"
# apache-stop.sh kills whatever listens on the port, which may be a real worktree of this Mac.
printf '#!/bin/bash\nexit 0\n' > "$T/bin/lsof"
cat > "$T/bin/gh" <<'GH'
#!/bin/bash
# Stand-in for GitHub: one pull request per repo, kept in $GH_DIR/pr as "<state> <head>", merged for real in the bare origin.
set -eu
origin="$GH_DIR/origin.git"
branch=claude/feat
option() { local want="$1"; shift; while [[ $# -gt 0 ]]; do [[ "$1" == "$want" ]] && { echo "$2"; return; }; shift; done; }
pr() { cat "$GH_DIR/pr" 2>/dev/null || true; }
case "$1 $2" in
    "pr list")
        [[ "$(pr)" == OPEN* ]] && json='[{"number":1}]' || json='[]'
        jq -r "$(option --jq "$@")" <<< "$json" ;;
    "pr create")
        echo "OPEN" > "$GH_DIR/pr"; echo "https://github.com/o/r/pull/1" ;;
    "pr view")
        [[ -e "$GH_DIR/down" ]] && { echo "gh: HTTP 502" >&2; exit 1; }
        read -r state head <<< "$(pr)"
        [[ "$state" == OPEN ]] && head=$(git --git-dir="$origin" rev-parse "refs/heads/$branch")
        jq -nr --arg state "$state" --arg headRefOid "$head" "{state: \$state, headRefOid: \$headRefOid} | $(option --jq "$@")" ;;
    "pr merge")
        echo "$*" >> "$GH_DIR/merges"
        head=$(git --git-dir="$origin" rev-parse "refs/heads/$branch"); want=$(option --match-head-commit "$@")
        [[ -z "$want" || "$want" == "$head" ]] || { echo "Head branch was modified. Review and try the merge again." >&2; exit 1; }
        [[ -e "$GH_DIR/queue" ]] && { echo "will be added to the merge queue"; exit 0; }
        base=$(git --git-dir="$origin" rev-parse refs/heads/main)
        tree=$(git --git-dir="$origin" merge-tree --write-tree "$base" "$head") || { echo "merge conflict" >&2; exit 1; }
        git --git-dir="$origin" update-ref refs/heads/main \
            "$(git --git-dir="$origin" commit-tree "$tree" -p "$base" -p "$head" -m "Merge pull request #1")"
        echo "MERGED $head" > "$GH_DIR/pr"
        [[ -e "$GH_DIR/down_after_merge" ]] && touch "$GH_DIR/down"
        if [[ -e "$GH_DIR/merges_but_fails" ]]; then exit 1; fi ;;
    "api graphql")
        [[ -e "$GH_DIR/meanwhile" ]] && bash "$GH_DIR/meanwhile"
        [[ -e "$GH_DIR/down" ]] && { echo "gh: HTTP 502" >&2; exit 1; }
        if [[ "$*" == *"history("* ]]; then
            jq -s '{data:{repository:{ref:{target:{history:{nodes: map({statusCheckRollup:{contexts:{nodes:[.]}}})}}}}}}' "$GH_DIR/base"
        else
            empty=$(cat "$GH_DIR/empty_answers" 2>/dev/null || echo 0)
            if [[ $empty -gt 0 ]]; then echo $((empty-1)) > "$GH_DIR/empty_answers"; runs=/dev/null; else runs="$GH_DIR/runs"; fi
            jq -s --slurpfile suites "$GH_DIR/suites" '{data:{repository:{object:{checkSuites:{nodes:$suites},
                statusCheckRollup:(if length == 0 then null else {contexts:{pageInfo:{hasNextPage:false,endCursor:null},nodes:.}} end)}}}}' "$runs"
        fi ;;
    *) echo "gh stand-in: $*" >&2; exit 1 ;;
esac
GH
chmod +x "$T/bin/gh" "$T/bin/lsof"
export PATH="$T/bin:$PATH"

# check_run <name> <conclusion, or a status that is not finished> [<started>] [<event>]
check_run() {
    jq -nc --arg n "$1" --arg c "$2" --arg at "${3:-2027-01-01T10:00:00Z}" --arg e "${4:-pull_request}" '
        ($c | IN("QUEUED", "IN_PROGRESS")) as $open
        | {__typename: "CheckRun", name: $n, detailsUrl: "https://github.com/o/r/runs/\($n)",
           status: (if $open then $c else "COMPLETED" end), conclusion: (if $open then null else $c end),
           startedAt: (if $c == "QUEUED" then null else $at end),
           checkSuite: {workflowRun: {event: $e, workflow: {name: "ci"}}}}'
}
commit_status() { jq -nc --arg n "$1" --arg s "$2" '{__typename: "StatusContext", context: $n, state: $s, targetUrl: "https://ci.example/\($n)", createdAt: "2027-01-01T10:00:00Z"}'; }
# suite <status> <conclusion> <number of jobs>
suite() {
    jq -nc --arg s "$1" --arg c "$2" --argjson jobs "$3" '{status: $s, conclusion: (if $c == "" then null else $c end), createdAt: "2027-01-01T10:00:00Z",
        checkRuns: {totalCount: $jobs}, workflowRun: {url: "https://github.com/o/r/actions/1", event: "pull_request", workflow: {name: "ci"}}}'
}

# A repo with origin, one worktree `feat` and one commit in it. Sets R (main checkout), W (worktree), GH_DIR.
n=0
fresh() {
    n=$((n+1)); export GH_DIR="$T/$group-$n"; R="$GH_DIR/repo"; W="$R/.worktrees/feat"
    mkdir "$GH_DIR"; : > "$GH_DIR/runs"; : > "$GH_DIR/suites"; : > "$GH_DIR/base"
    git init -q --bare -b main "$GH_DIR/origin.git"
    git init -q -b main "$R"
    printf 'one\ntwo\nthree\n' > "$R/app.php"; printf '.worktrees/\n' > "$R/.gitignore"
    if [[ "${1:-}" == "--workflow" ]]; then mkdir -p "$R/.github/workflows"; printf 'on:\n  pull_request:\njobs: {}\n' > "$R/.github/workflows/ci.yml"; fi
    git -C "$R" add -A; git -C "$R" commit -qm init
    git -C "$R" remote add origin "$GH_DIR/origin.git"; git -C "$R" push -q -u origin main 2>/dev/null
    (cd "$R" && "$SH" "$PLUGIN/scripts/feature-create.sh" feat >/dev/null 2>"$GH_DIR/create" || cat "$GH_DIR/create")
    # A port no worktree of this Mac can have: teardown deletes /tmp/apache-<port>.*
    jq '.features.feat.port = 1' "$R/.worktrees/state.json" > "$GH_DIR/state" && mv "$GH_DIR/state" "$R/.worktrees/state.json"
    printf 'new\n' > "$W/new.php"; git -C "$W" add -A; git -C "$W" commit -qm "feat: new"
}
# merge [<option>...]: sets out and code
merge() { out=$(cd "$W" && "$SH" "$PLUGIN/scripts/merge.sh" "$@" 2>&1); code=$?; }
on_main() { git --git-dir="$GH_DIR/origin.git" cat-file -e "main:$1" 2>/dev/null; }
kept() { [[ -d "$W" && ! -e "$GH_DIR/merges" ]] && git -C "$R" show-ref -q --verify refs/heads/claude/feat && ! on_main new.php && [[ $(jq '.features | has("feat")' "$R/.worktrees/state.json") == true ]]; }
gone() { [[ ! -d "$W" ]] && ! git -C "$R" show-ref -q --verify refs/heads/claude/feat && on_main new.php && [[ $(jq '.features | has("feat")' "$R/.worktrees/state.json") == false ]]; }
# refuses <exit code> <text> <name>: nothing was merged, and the worktree and the branch are there
refuses() { [[ $code -eq $1 && "$out" == *"$2"* ]] && kept && ok "$3" || bad "$3 (exit $code)" "$out"; }
merges()  { [[ $code -eq 0 ]] && gone && ok "$1" || bad "$1 (exit $code)" "$out"; }

plain() {
    echo "== without checks"
    fresh; head=$(git -C "$W" rev-parse HEAD); merge
    merges "merges and clears up"
    [[ -f "$R/new.php" ]] && ok "the main checkout has the merge" || bad "main checkout" "$(git -C "$R" log --oneline -3)"
    [[ "$(cat "$GH_DIR/merges")" == *"--match-head-commit $head"* ]] && ok "the merge names the commit" || bad "match-head-commit" "$(cat "$GH_DIR/merges")"
    fresh; touch "$GH_DIR/merges_but_fails"; merge; merges "gh fails after the merge went through: clears up"
    fresh; touch "$GH_DIR/queue"; merge; [[ $code -eq 2 && -d "$W" ]] && ok "gh says yes but the pull request is not merged: keeps the worktree" || bad "merge queue (exit $code)" "$out"
    fresh; touch "$GH_DIR/down_after_merge"; merge; [[ $code -eq 2 && -d "$W" && "$out" == *"unknown whether"* ]] && ok "GitHub falls silent during the merge: keeps the worktree and says so" || bad "silent GitHub (exit $code)" "$out"
}

push() {
    echo "== push"
    fresh
    printf '#!/bin/sh\necho "no pushes today" >&2\nexit 1\n' > "$GH_DIR/origin.git/hooks/pre-receive"; chmod +x "$GH_DIR/origin.git/hooks/pre-receive"
    merge; refuses 2 "no pushes today" "a refused push stops, and its reason is shown"
    git -C "$W" checkout -q -b other; git -C "$W" commit -q --allow-empty -m "on another branch"; rm "$GH_DIR/origin.git/hooks/pre-receive"
    merge; refuses 2 "origin has" "origin has another commit than the worktree: stops"
    git -C "$W" checkout -q claude/feat; printf 'x\n' >> "$W/new.php"; merge; refuses 2 "uncommitted changes" "uncommitted changes stop"
    git -C "$W" checkout -q new.php; echo "echo later > '$W/later.php'" > "$GH_DIR/meanwhile"; merge; refuses 2 "later.php" "new work in the worktree while the checks are read: stops"
}

at() {
    echo "== --at"
    fresh; old=$(git -C "$W" rev-parse HEAD); git -C "$W" commit -q --allow-empty -m "one more"
    merge --at "$old"; refuses 2 "stands at" "another commit than the head stops"
    merge --at 1234567; refuses 2 "1234567" "an unknown commit stops"
    merge --at; refuses 2 "--at" "--at without a commit stops"
    merge --att "$old"; refuses 2 "--att" "an unknown option stops"
    merge --force --at "$(git -C "$W" rev-parse --short HEAD)"; merges "the head, also as a short name, merges"
}

checks() {
    echo "== checks"
    fresh
    { check_run unit SUCCESS; check_run e2e IN_PROGRESS; } > "$GH_DIR/runs"; merge; refuses 3 "e2e" "a running check gives 3 and its name"
    check_run e2e QUEUED > "$GH_DIR/runs"; merge; refuses 3 "e2e" "a queued one too"
    commit_status deploy PENDING > "$GH_DIR/runs"; merge; refuses 3 "deploy" "a pending commit status too"
    check_run unit SUCCESS > "$GH_DIR/runs"; suite IN_PROGRESS "" 1 > "$GH_DIR/suites"; merge; refuses 3 "ci" "a workflow between two jobs still runs"
    suite COMPLETED FAILURE 0 > "$GH_DIR/suites"; merge; refuses 4 "ci" "a workflow that could not start is red"
    : > "$GH_DIR/suites"
    { check_run unit FAILURE; check_run e2e SUCCESS; } > "$GH_DIR/runs"; merge; refuses 4 "https://github.com/o/r/runs/unit" "a red check gives 4 and its link"
    { check_run unit FAILURE; check_run e2e IN_PROGRESS; } > "$GH_DIR/runs"; merge; refuses 4 "unit" "red counts before running"
    commit_status deploy FAILURE > "$GH_DIR/runs"; merge; refuses 4 "https://ci.example/deploy" "a red commit status gives 4"
    check_run unit CANCELLED > "$GH_DIR/runs"; merge; refuses 4 "unit" "a cancelled check is not green"
    { check_run unit SUCCESS; check_run unit FAILURE 2027-01-01T11:00:00Z; } > "$GH_DIR/runs"; merge; refuses 4 "unit" "the newer run is red"
    { check_run unit SUCCESS "" push; check_run unit FAILURE; } > "$GH_DIR/runs"; merge; refuses 4 "unit" "green for the push does not hide red for the pull request"
    { check_run unit FAILURE; check_run unit QUEUED; } > "$GH_DIR/runs"; merge; refuses 3 "unit" "a red check that was started again runs"
    touch "$GH_DIR/down"; merge; refuses 2 "HTTP 502" "GitHub can't say: stops"; rm "$GH_DIR/down"
    { check_run unit FAILURE; check_run unit SUCCESS 2027-01-01T11:00:00Z; check_run docs SKIPPED; check_run lint NEUTRAL; commit_status deploy SUCCESS; } > "$GH_DIR/runs"
    suite COMPLETED SUCCESS 3 > "$GH_DIR/suites"; merge; merges "green, skipped, neutral, and red before the newest run: merges"
}

late() {
    echo "== checks that register late"
    fresh --workflow; echo 1 > "$GH_DIR/empty_answers"; check_run unit IN_PROGRESS > "$GH_DIR/runs"
    WTF_CHECKS_WAIT=20 merge; refuses 3 "unit" "waits for them when a workflow runs on pull requests"
    check_run unit SUCCESS "" push > "$GH_DIR/runs"; { check_run unit SUCCESS "" push; check_run e2e FAILURE; } > "$GH_DIR/later"
    (sleep 2; mv "$GH_DIR/later" "$GH_DIR/runs") & WTF_CHECKS_WAIT=20 merge; refuses 4 "e2e" "green for the push alone is not enough"; wait
    : > "$GH_DIR/runs"; WTF_CHECKS_WAIT=1 merge; merges "none after the wait: merges"
    fresh; start=$SECONDS; WTF_CHECKS_WAIT=20 merge; [[ $((SECONDS - start)) -lt 10 ]] && merges "no such workflow: does not wait" || bad "no wait" "$((SECONDS - start)) s"
}

known_red() {
    echo "== --known-red"
    fresh; check_run unit FAILURE > "$GH_DIR/runs"
    merge --known-red unit; refuses 4 "not red on main" "red only here stays red"
    { check_run unit FAILURE; check_run unit SUCCESS 2027-01-01T11:00:00Z push; } > "$GH_DIR/base"; merge --known-red unit; refuses 4 "not red on main" "repaired on the base since: stays red"
    { check_run unit SUCCESS; check_run unit FAILURE 2027-01-01T11:00:00Z push; check_run unit CANCELLED 2027-01-01T12:00:00Z push; check_run unit IN_PROGRESS 2027-01-01T13:00:00Z push; } > "$GH_DIR/base"
    merge; refuses 4 "unit" "red on both, but not named: stays red"
    { check_run unit FAILURE; check_run e2e FAILURE; } > "$GH_DIR/runs"; merge --known-red unit; refuses 4 "e2e" "another red check stops"
    { check_run unit FAILURE; check_run e2e IN_PROGRESS; } > "$GH_DIR/runs"; merge --known-red unit; refuses 3 "e2e" "a running one is waited for"
    check_run unit CANCELLED > "$GH_DIR/runs"; merge --known-red unit; refuses 4 "unit" "a cancelled one is no known fault"
    { check_run unit FAILURE; check_run e2e SUCCESS; } > "$GH_DIR/runs"; merge --known-red unit --known-red e2e; merges "red here and on the base: merges"
}

undoes() {
    echo "== --undoes"
    # undo_repo: main has a change of app.php that the worktree can undo
    undo_repo() {
        fresh; git -C "$W" reset -q --hard HEAD~1
        printf 'one\n2\nthree\n' > "$R/app.php"; git -C "$R" commit -qam "two is 2"; undone=$(git -C "$R" rev-parse HEAD)
        printf 'later\n' > "$R/new.php"; git -C "$R" add -A; git -C "$R" commit -qm "later"; git -C "$R" push -q 2>/dev/null
        git -C "$W" merge -q --ff-only main
        check_run unit FAILURE > "$GH_DIR/runs"
    }
    unmerged() { [[ $code -eq 2 && "$out" == *"$1"* && -d "$W" && ! -e "$GH_DIR/merges" ]] && ok "$2" || bad "$2 (exit $code)" "$out"; }
    undo_repo; merge --undoes; unmerged "nothing" "nothing to undo stops"
    git -C "$W" revert --no-edit "$undone" >/dev/null
    merge; [[ $code -eq 4 ]] && ok "a revert without --undoes needs its checks" || bad "revert without --undoes (exit $code)" "$out"
    git -C "$W" commit -q --allow-empty -m "fix: something else"; merge --undoes; unmerged "something else" "a commit that is no revert stops"
    git -C "$W" reset -q --hard HEAD~1; printf 'more\n' > "$W/more.php"; git -C "$W" add -A; git -C "$W" commit -q --amend --no-edit
    merge --undoes; unmerged "two is 2" "a revert with something added stops"
    git -C "$W" rm -qf more.php; git -C "$W" commit -q --amend --no-edit; git -C "$W" push -qf origin claude/feat; merge --undoes
    [[ $code -eq 0 && ! -d "$W" && "$(cat "$R/app.php")" == $'one\ntwo\nthree' && -f "$R/new.php" ]] && ok "a pure revert merges although a check is red" || bad "pure revert (exit $code)" "$out"
    fresh; check_run unit FAILURE > "$GH_DIR/runs"; git -C "$W" revert --no-edit HEAD >/dev/null; merge --undoes; unmerged "feat: new" "a revert of a commit that is not on the base stops"
    undo_repo; git -C "$R" checkout -q -b side HEAD~2; printf 'side\n' > "$R/side.php"; git -C "$R" add -A; git -C "$R" commit -qm side; git -C "$R" checkout -q main
    git -C "$R" merge -q --no-ff -m "Merge side" side; git -C "$R" push -q 2>/dev/null; git -C "$W" merge -q --ff-only main
    git -C "$W" revert -m 1 --no-edit HEAD >/dev/null; merge --undoes
    [[ $code -eq 0 && ! -f "$R/side.php" && -f "$R/new.php" ]] && ok "the revert of a merge merges" || bad "revert of a merge (exit $code)" "$out"
}

main_checkout() {
    echo "== main checkout"
    fresh; printf 'mine\n' > "$R/new.php"; merge
    [[ $code -eq 5 && "$out" == *"git -C $R pull"* && "$(cat "$R/new.php")" == mine ]] && gone && ok "can't follow: clears up, gives 5 and says what to do" || bad "main checkout in the way (exit $code)" "$out"
    fresh; git -C "$R" checkout -q -b topic; topic=$(git -C "$R" rev-parse topic); merge
    [[ "$out" == *"is on topic"* && $(git -C "$R" rev-parse topic) == "$topic" && $(git -C "$R" rev-parse main) == $(git --git-dir="$GH_DIR/origin.git" rev-parse main) ]] && merges "on another branch: updates only the base branch" || bad "main checkout on topic (exit $code)" "$out"
    fresh; git -C "$R" commit -q --allow-empty -m "not pushed"; git -C "$R" checkout -q -b topic; merge
    [[ $code -eq 5 ]] && gone && ok "on another branch, and the base branch has own commits: gives 5" || bad "diverged base (exit $code)" "$out"
}

parallel() {
    echo "== many worktrees at once"
    fresh
    for i in 1 2 3 4 5 6 7 8; do (cd "$R" && "$SH" "$PLUGIN/scripts/feature-create.sh" "p$i" > "$GH_DIR/p$i" 2>&1) & done; wait
    state="$R/.worktrees/state.json"
    [[ $(jq '[.features | keys[] | select(startswith("p"))] | length' "$state") == 8 && $(git -C "$R" worktree list | grep -c '/p[1-8] ') == 8 ]] && ok "8 creates give 8 worktrees, all registered" || bad "parallel creates" "$(jq -c '.features|keys' "$state"; cat "$GH_DIR"/p?)"
    [[ $(jq '[.features[].port] | length == (unique | length)' "$state") == true ]] && ok "each has its own port" || bad "ports" "$(jq -c '[.features[].port]' "$state")"
    rm -f "$state"; rm -rf "$GH_DIR"/p?
    for i in 1 2 3 4 5 6 7 8; do (cd "$R" && source "$PLUGIN/lib/worktree-state.sh" && state_init && state_put "q$i" '{"port":1}') > "$GH_DIR/q$i" 2>&1 & done; wait
    [[ $(jq '.features | length' "$state") == 8 ]] && ok "also when state.json does not exist yet" || bad "first use in parallel" "$(cat "$GH_DIR"/q? "$state")"
}

groups="plain push at checks late known_red undoes main_checkout parallel"
for group in $groups; do
    ("$group"; echo "$pass $fail" > "$T/$group.count") > "$T/$group.out" 2>&1 &
done
wait
for group in $groups; do
    cat "$T/$group.out"
    read -r p f < "$T/$group.count" || { p=0; f=1; echo "  FAIL $group did not reach its end"; }
    pass=$((pass+p)); fail=$((fail+f))
done

rm -rf "$T"
echo "== $pass passed, $fail failed ($SH)"
[[ $fail -eq 0 ]]
