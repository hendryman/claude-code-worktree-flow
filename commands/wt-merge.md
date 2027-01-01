---
allowed-tools: Bash
description: PR + merge current worktree's branch into main, then tear down
---

From inside a worktree: push → create/find PR → look at its checks → merge (merge commit by default) → pull main in the main checkout → kill apache → remove worktree → drop from state.

## Process

1. First, confirm with the user by showing:
   - The feature slug + branch
   - Uncommitted file count (if >0, they must /wt-commit first)
   - Target base branch

   If there are uncommitted changes, refuse and suggest `/wt-commit`.

2. Run:
   ```
   bash ${CLAUDE_PLUGIN_ROOT}/scripts/merge.sh
   ```

3. Act on the exit code:

   | Exit | Meaning | What to do |
   |---|---|---|
   | 0 | Merged, worktree gone | Report |
   | 2 | Refused or failed; the reason is in the output | Repair the reason, run it again |
   | 3 | A check still runs | Wait with `gh pr checks <number> --watch` in the background, then run it again |
   | 4 | A check is red | Read its log and repair it. See below |
   | 5 | Merged and torn down, but the main checkout could not follow | Say so, with the command from the output. Don't throw away anything in the main checkout |

   After 2, 3 and 4 the worktree and the branch are still there, and nothing was merged, unless the output says that this is unknown. Never merge around it with `gh pr merge`.

   **A red check that is red on the base branch too**: compare the failing tests of both runs. Only if no test fails here
   that passes there, name the old faults in the pull request (`gh pr comment`) and run the script again with
   `--known-red "<check>"` for each such check, with the name as the script prints it.

4. Report results: PR number, merge SHA, confirmation of teardown.

$ARGUMENTS
