#!/bin/bash
# checks.sh <commit> <base-branch> [--known-red <check>]...
#   Asks GitHub whether the checks of exactly this commit are green: check runs, commit statuses, and workflows that have
#   not created their runs yet. Run it inside the repo, with origin/<base-branch> fetched.
#
#   Of several runs of a check only the newest counts. Skipped and neutral are green; cancelled is not, as nothing was
#   tested. Where a workflow runs on pull requests, its checks get up to a minute to appear (WTF_CHECKS_WAIT, in seconds).
#
#   --known-red <check>: this check may be red, if its newest result on the base branch is red too. Repeatable.
#
# Exit codes: 0 all green, or there are no checks; 2 GitHub gave no answer; 3 a check still runs; 4 a check is red.

set -eu

[[ $# -ge 2 ]] || { echo "usage: checks.sh <commit> <base-branch> [--known-red <check>]..." >&2; exit 2; }
COMMIT="$1"
BASE_BRANCH="$2"
shift 2
KNOWN='[]'
while [[ $# -gt 0 ]]; do
    [[ "$1" == "--known-red" && -n "${2:-}" ]] || { echo "ERROR: checks.sh does not understand '$1'" >&2; exit 2; }
    KNOWN=$(jq -c --arg name "$2" '. + [$name]' <<< "$KNOWN")
    shift 2
done

CHECK_FIELDS='
    __typename
    ... on CheckRun { name status conclusion startedAt detailsUrl checkSuite { workflowRun { event workflow { name } } } }
    ... on StatusContext { context state targetUrl createdAt }'

COMMIT_QUERY='query($owner: String!, $name: String!, $commit: GitObjectID!, $endCursor: String) {
  repository(owner: $owner, name: $name) { object(oid: $commit) { ... on Commit {
    checkSuites(first: 100) { nodes {
      status conclusion createdAt checkRuns(first: 1) { totalCount } workflowRun { url event workflow { name } } } }
    statusCheckRollup { contexts(first: 100, after: $endCursor) {
      pageInfo { hasNextPage endCursor } nodes { '"$CHECK_FIELDS"' } } }
  } } }
}'

BASE_QUERY='query($owner: String!, $name: String!, $ref: String!) {
  repository(owner: $owner, name: $name) { ref(qualifiedName: $ref) { target { ... on Commit {
    history(first: 100) { nodes { statusCheckRollup { contexts(first: 100) { nodes { '"$CHECK_FIELDS"' } } } } }
  } } } }
}'

# Brings check runs, commit statuses and workflows into one shape. A run that waits has no start yet, and "queued" sorts
# after every date, so it counts as the newest.
JQ_CHECKS='
def verdict:
    {SUCCESS: "green", NEUTRAL: "green", SKIPPED: "skipped", PENDING: "running", EXPECTED: "running",
     FAILURE: "red", ERROR: "red", TIMED_OUT: "red", STARTUP_FAILURE: "red"}[. // ""] // "unfinished";
def state: if .status == "COMPLETED" then .conclusion | verdict else "running" end;
def check:
    if .__typename == "CheckRun" then
        {name, workflow: .checkSuite.workflowRun.workflow.name, event: .checkSuite.workflowRun.event,
         at: (.startedAt // "queued"), url: .detailsUrl, state: state}
    else
        {name: .context, workflow: null, event: null, at: .createdAt, url: .targetUrl, state: (.state | verdict)}
    end;
def newest(key): group_by(key) | map(max_by(.at));
'

# Prints the newest run of each check of the commit. The same check for the push and for the pull request are two: the
# second one tests the branch merged with its base. A workflow stands for itself while the jobs that have begun are done
# and others follow, and when it ended without any job.
commit_checks() {
    local answer
    answer=$(gh api graphql --paginate -F owner='{owner}' -F name='{repo}' -F commit="$COMMIT" -f query="$COMMIT_QUERY") || return 1
    jq -s "$JQ_CHECKS"'
        map(.data.repository.object // error("GitHub does not know this commit"))
        | (map(.statusCheckRollup.contexts.nodes[]? | check) | newest([.name, .workflow, .event])) as $checks
        | (.[0].checkSuites.nodes
            | map(select(.workflowRun) | {name: .workflowRun.workflow.name, workflow: .workflowRun.workflow.name,
                event: .workflowRun.event, at: .createdAt, url: .workflowRun.url, state: state, jobs: .checkRuns.totalCount})
            | newest([.workflow, .event])) as $workflows
        | $checks + ($workflows | map(. as $w | select(
            if .state == "running" then all($checks[]; [.workflow, .event, .state] != [$w.workflow, $w.event, "running"])
            else .jobs == 0 and .state != "green" and .state != "skipped" end)))
    ' <<< "$answer"
}

# Prints the newest result of each check in the last 100 commits of the base branch. Its head alone is not enough: a check
# that runs only on pull requests has its results on the commits that were merged.
base_checks() {
    local answer
    answer=$(gh api graphql -F owner='{owner}' -F name='{repo}' -F ref="refs/heads/$BASE_BRANCH" -f query="$BASE_QUERY") || return 1
    jq "$JQ_CHECKS"'
        [.data.repository.ref.target.history.nodes[].statusCheckRollup.contexts.nodes[]? | check
            | select(.state == "green" or .state == "red")]
        | newest([.name, .workflow])
    ' <<< "$answer"
}

runs_on_pull_requests() {
    local trigger="^[[:space:]]*(- *)?[\"']?pull_request(_target)?[\"']?[[:space:]]*(:|#|\$)|^[\"']?on[\"']?:.*pull_request"
    git grep -qE "$trigger" "$COMMIT" -- .github/workflows || git grep -qE "$trigger" "origin/$BASE_BRANCH" -- .github/workflows
}

# Prints one line for each check in the given states.
list() {
    jq -r --argjson states "$1" '.[] | select(.state | IN($states[])) | "  \(.name)\(if .state == "unfinished" then " (cancelled or not finished)" else "" end)  \(.url // "")"' <<< "$CHECKS"
}

give_up() { echo "ERROR: GitHub did not say how the checks of ${COMMIT:0:7} stand." >&2; exit 2; }

CHECKS=$(commit_checks) || give_up
if runs_on_pull_requests; then
    deadline=$((SECONDS + ${WTF_CHECKS_WAIT:-60}))
    while [[ $SECONDS -lt $deadline ]] \
        && jq -e 'all(.[]; .state == "green" or .state == "skipped") and all(.[]; (.event // "") | startswith("pull_request") | not)' <<< "$CHECKS" >/dev/null; do
        sleep 3
        CHECKS=$(commit_checks) || give_up
    done
fi

if jq -e --argjson known "$KNOWN" 'any(.[]; .state == "red" and (.name | IN($known[])))' <<< "$CHECKS" >/dev/null; then
    BASE_CHECKS=$(base_checks) || give_up
    CHECKS=$(jq --argjson known "$KNOWN" --argjson base "$BASE_CHECKS" '
        map(. as $c | if .state == "red" and (.name | IN($known[])) then
            .state = (if any($base[]; .name == $c.name and .workflow == $c.workflow and .state == "red") then "known" else "new" end)
        else . end)' <<< "$CHECKS")
    known=$(list '["known"]')
    [[ -n "$known" ]] && printf 'Red on %s too, as you said:\n%s\n' "$BASE_BRANCH" "$known"
    new=$(list '["new"]')
    [[ -n "$new" ]] && printf 'Named with --known-red, but not red on %s:\n%s\n' "$BASE_BRANCH" "$new" >&2
fi

red=$(list '["red", "new", "unfinished"]')
if [[ -n "$red" ]]; then
    printf 'Checks of %s that are red:\n%s\n' "${COMMIT:0:7}" "$red" >&2
    exit 4
fi
running=$(list '["running"]')
if [[ -n "$running" ]]; then
    printf 'Checks of %s that still run:\n%s\n' "${COMMIT:0:7}" "$running" >&2
    exit 3
fi
jq -r --arg commit "${COMMIT:0:7}" 'if length == 0 then "Checks: none for \($commit)" else "Checks: \(length) of \($commit), all done" end' <<< "$CHECKS"
