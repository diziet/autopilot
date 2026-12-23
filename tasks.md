# Autopilot Implementation Guide

Autonomous PR pipeline extracted from devops `scripts/pr-pipeline/`. Each task produces a working, testable commit. Reference the full plan document (provided via context files) for architecture details, config schema, and state machine documentation.

All modules that call the `gh` API should use `AUTOPILOT_TIMEOUT_GH` for the timeout.

## Task 1: Project scaffold and Makefile

Set up repository structure with README.md (stub), Makefile (with `test`, `lint`, `install` targets), empty directories (bin/, lib/, prompts/, reviewers/, examples/, docs/, tests/). The Makefile should run `bats tests/` for `make test` so the test gate works from the first task onward. `make lint` should run `shellcheck` on all `.sh` files in bin/ and lib/. Include a trivial `tests/test_smoke.bats` that passes. Do NOT overwrite CLAUDE.md or .gitignore — they already exist.

## Task 2: Config loading

Implement lib/config.sh. Define all `AUTOPILOT_*` variables with built-in defaults (see complete config schema in section 4 of the plan — all variables listed there must be included). Parse `autopilot.conf` then `.autopilot/config.conf` if they exist — line-by-line, only accepting lines matching `^AUTOPILOT_[A-Z_]*=` (do NOT use `source` — security risk). Snapshot env vars before parsing, restore after (so env always wins over file values). Log effective config with source annotations. Write `tests/test_config.bats` covering: defaults only, file override, env override, missing file, partial config.

## Task 3: State management — state read/write, logging, counters

Implement lib/state.sh. On the first run, `init_pipeline` must create the `.autopilot/` directory tree, including state.json, logs/, and locks/. Implement state reads and atomic writes using a temporary file and mv. Implement `log_msg` with log rotation based on `AUTOPILOT_MAX_LOG_LINES` and `update_status` for state transitions. Add the generic counter helpers (`_get_counter`, `_increment_counter`, `_reset_counter`). Add public API wrappers to track retries (`get_retry_count`, `increment_retry`, `reset_retry`) and test fixes (`get_test_fix_retries`, `increment_test_fix_retries`, `reset_test_fix_retries`). Source lib/config.sh and use `AUTOPILOT_*` variables for all constants. Write `tests/test_state.bats` to test state transitions, counter operations, and initialization.

## Task 4: Lock management and task parsing

Extract lock management into lib/state.sh (or keep alongside existing state code): `acquire_lock`, `release_lock`, stale lock detection based on `AUTOPILOT_STALE_LOCK_MINUTES` and dead PID checks. Create task file parsing (can be in state.sh or a separate lib/tasks.sh): both `## Task N` and `### PR N` formats, auto-detect tasks file (`tasks.md` then `*implementation*guide*.md`). Implement `AUTOPILOT_CONTEXT_FILES` config variable (colon-separated paths parsed into an array). Write `tests/test_locks.bats` and `tests/test_task_parsing.bats`.

## Task 5: Claude invocation helpers

Create lib/claude.sh with shared functions for all modules that start agents. `build_claude_cmd` builds the full command from the configured command, flags, output format, and optional config directory. `extract_claude_text` parses Claude's JSON output and returns the `.result` text field. `run_claude` enforces a timeout and uses `unset CLAUDECODE` for isolation. Write `tests/test_claude.bats`.

## Task 6: Preflight checks

Implement lib/preflight.sh. Check for claude, gh, jq, git, and timeout. Use the configured path for the claude command. On macOS, explain how to install timeout with `brew install coreutils`. Verify that the working directory is in a Git repo, the working tree is clean, and gh is authenticated. Check that the tasks file and CLAUDE.md exist. Use `[[ -t 0 ]]` to detect non-interactive mode. In non-interactive mode, log a CRITICAL message and exit if `AUTOPILOT_CLAUDE_FLAGS` lacks `--dangerously-skip-permissions`. Write `tests/test_preflight.bats`.

## Task 7: Git operations

Create lib/git-ops.sh. Move branch creation, commits, PR creation, and PR title extraction from the coder agent to the pipeline. Implement `_extract_pr_title()` to look for the `TITLE:` prefix anywhere in Claude's output. If the prefix is missing, use the oldest commit as the fallback. Implement `_extract_pr_body()`. Use Claude to generate the PR description from the diff. Write `tests/test_git_ops.bats`.

## Task 8: Coder agent, hooks, and prompts

Implement lib/coder.sh. Invoke Claude with the lib/claude.sh helpers and the configured timeout and account. Read prompts/implement.md at runtime. Include the context files listed in `AUTOPILOT_CONTEXT_FILES`. Instruct the coder to commit changes as it works. Create lib/hooks.sh to install lint and test Stop hooks that validate the coder agent's edits in real time. Install the hooks before starting the coder or fixer and remove them afterward. Create all prompt files in prompts/: implement.md, fix-and-merge.md, merge-review.md, fix-tests.md, diagnose.md, spec-compliance.md, summarize.md. Name branches `${AUTOPILOT_BRANCH_PREFIX}/task-N`. Write `tests/test_coder.bats` and `tests/test_hooks.bats`.

## Task 9: Test gate

Implement lib/testgate.sh. Support custom test command from `AUTOPILOT_TEST_CMD` — when set, bypass the allowlist entirely. Auto-detect if not configured: check for pytest, npm test, bats, make test (in that order). Add `bats` to the allowlist. Support background execution in a detached git worktree for parallel test+review. Use Stop hook SHA flags to skip redundant re-runs when the coder's hooks already verified tests pass. Export exit code constants used by postfix.sh and merger.sh. Write `tests/test_testgate.bats`.

## Task 10: Session cache and pre-warming

Create lib/session-cache.sh. Pre-warm Claude sessions with project context. Cache sessions by the content hashes of project files (CLAUDE.md and context files). Invalidate the cache when the hashes change. Use a `realpath` shim that works on macOS. Write `tests/test_session_cache.bats`.

## Task 11: Fixer agent with session resume

Implement lib/fixer.sh. Use the helpers in lib/claude.sh. Read the timeout and account from config. Fetch review comments from the GitHub API with `gh api`. Use `--resume` to resume a session. Look for the session in the fixer JSON first, then the coder JSON. If neither has a session, start a new one. Use lib/hooks.sh to install coder hooks before spawning the fixer. Include diagnosis hints from the merger rejection in the fixer prompt. Write `tests/test_fixer.bats`.

## Task 12: Reviewer core — diff fetching and parallel review execution

Build the first half of lib/reviewer.sh. Fetch PR diff with metadata header via `gh pr diff`. Guard against oversized diffs (`AUTOPILOT_MAX_DIFF_BYTES`). Create reviewer persona files in reviewers/: general.md, security.md, performance.md, dry.md, design.md. For each persona in `AUTOPILOT_REVIEWERS`, spawn Claude in parallel with persona prompt + diff piped via stdin. Use `AUTOPILOT_TIMEOUT_REVIEWER_CLAUDE` as per-call timeout and `AUTOPILOT_TIMEOUT_REVIEWER` as outer timeout. Write `tests/test_reviewer.bats`.

## Task 13: Reviewer posting — comment formatting, dedup, clean-review skip, and state update

Build the second half of lib/reviewer.sh. Include the reviewer's display name and SHA tag in each review comment. Post comments with `gh pr comment`. Track reviewed SHAs in `.autopilot/reviewed.json`. Skip posting if the reviewer's response matches the "no issues" sentinel. Tell the dispatcher when all reviewers report no issues so it can move directly from reviewed to fixed. Write `tests/test_reviewer_posting.bats`.

## Task 14: Post-fix verification

Implement lib/postfix.sh. Run test gate after fixer completes. Spawn fix-tests agent if tests fail. Include fixer push verification (SHA comparison before/after). Graceful degradation if `gh api` fails. Write `tests/test_postfix.bats`.

## Task 15: Merger

Implement lib/merger.sh. Use the helpers in lib/claude.sh to invoke Claude and `extract_claude_text` to parse the APPROVE/REJECT response. Read the timeout (`AUTOPILOT_TIMEOUT_MERGER`, default 600s) and account from config. Squash-merge with `gh pr merge --squash`. Include diagnosis hints in rejection comments for the next fixer cycle. Write `tests/test_merger.bats`.

## Task 16: Smoke test — source all libs

Replace `tests/test_smoke.bats` from Task 1. Source all lib/*.sh files in a subshell. Verify that there are no syntax errors, variable conflicts, or function name collisions.

## Task 17: Context accumulation

Implement lib/context.sh. Run Claude in the background to generate task summaries without blocking the pipeline. Use `AUTOPILOT_TIMEOUT_SUMMARY` and `AUTOPILOT_MAX_SUMMARY_LINES`. Append the summaries to `.autopilot/completed-summary.md`. Write `tests/test_context.bats`.

## Task 18: Metrics tracking

Implement lib/metrics.sh. Record per-task metrics, phase durations, and token usage in CSV. Include the `test_fixing_sec` column. Use TIMER tags to measure sub-steps within each phase. Update the CSV header automatically when the schema changes. Do NOT include `extract_claude_text`. Task 5 defines it in lib/claude.sh. Write `tests/test_metrics.bats`.

## Task 19: Failure diagnosis

Implement lib/diagnose.sh. Spawn the diagnostician agent when the retry count reaches the limit. Select the log file for each state. For `test_fixing`, read the fix-tests log. Use the helpers in lib/claude.sh and read `AUTOPILOT_TIMEOUT_DIAGNOSE` from config. Write `tests/test_diagnose.bats`.

## Task 20: Spec compliance review

Implement lib/spec-review.sh. Use `AUTOPILOT_SPEC_REVIEW_INTERVAL` to set the review interval. When the value is 0, disable spec review entirely and skip the `should_run_spec_review` check. Use `AUTOPILOT_TIMEOUT_SPEC_REVIEW` for the review timeout. Use the helpers in lib/claude.sh. Write `tests/test_spec_review.bats`.

## Task 21: Dispatcher (main orchestrator)

Build bin/autopilot-dispatch. Check the PAUSE file and lock PID on each 15-second cron tick. Exit in <10ms when there is no work. Implement the full state machine, including `test_fixing`, the terminal state `completed`, and crash recovery in `merging`. Move directly from reviewed to fixed when all reviewers report no issues. Run the background test gate in parallel with the reviewer. Install coder hooks before spawning each agent and remove them afterward. Verify that the fixer pushed its changes. Reset stale branches for pending tasks. Include diagnosis hints from the merger rejection in the next fixer prompt. Write `tests/test_dispatcher.bats` to test state transitions with mocked functions.

## Task 22: Reviewer cron entry

Build bin/autopilot-review. Quick guards (same pattern as dispatcher). Two modes: (1) cron mode — detect `pr_open` state and run review cycle, (2) standalone mode — `autopilot-review PR_NUMBER` for ad-hoc review of any PR. Trigger review immediately on pr_open transition. Write `tests/test_review_entry.bats`.

## Task 23: Install script and examples

Implement `make install` target — verify dependencies (including macOS `timeout` check with guidance), symlink binaries to `~/.local/bin/` (or `PREFIX=` override), print setup instructions. Create `examples/autopilot.conf` (fully commented with all `AUTOPILOT_*` variables) and `examples/tasks.example.md`. Write `tests/test_install.bats`.

## Task 24: Documentation — README and getting-started

Write a full README.md that explains what the project does. Include a quick start, a state machine diagram, and requirements with a note about timeout on macOS. Write docs/getting-started.md covering prerequisites, installation, a walkthrough of the first project, how to pause and resume, and troubleshooting.

## Task 25: Documentation — configuration and task format

In docs/configuration.md, document all AUTOPILOT_* variables, account setup, custom reviewers, and the permission model, including TTY detection. In docs/task-format.md, explain both formats, give examples, and show how to configure context files with AUTOPILOT_CONTEXT_FILES.

## Task 26: Documentation — architecture

Write docs/architecture.md. Describe the state machine, including the transition when all reviewers report no issues. Explain the background test gate, coder hooks, crash recovery, locking and concurrency, metrics, and logging. Describe how prompts and reviewer personas work and how to add custom reviewers.

## Task 27: launchd scheduler

Replace crontab with native macOS launchd plists. Create two plist templates in `plists/`: `com.autopilot.dispatcher.plist` and `com.autopilot.reviewer.plist`. Make `StartInterval` configurable with a default of 15s. Add `make install-launchd` to copy the plists to `~/Library/LaunchAgents/`, substitute the project path and account number, and run `launchctl load`. Add `make uninstall-launchd` to unload and remove the plists. The plists should set `PATH`, `StandardOutPath` and `StandardErrorPath` for logging, and `KeepAlive=false`. Add a `bin/autopilot-schedule` helper that generates and installs plists for a given project directory. Write `tests/test_launchd.bats` to test plist generation and variable substitution.

## Task 28: Self-migration to launchd

Run `make install-launchd` for this project (`/Users/alex/projects/autopilot/autopilot`). Use account 1 for the dispatcher and account 2 for the reviewer. Verify that launchd has loaded both agents and runs them on schedule. Remove the autopilot crontab entries. Confirm that the pipeline continues to run under launchd by checking the launchd logs for at least one successful dispatcher tick.

## Task 29: Integration and stress tests

Add `tests/test_integration.bats` to test interactions between modules that unit tests miss. If a test reveals a real bug, fix it in the same PR.

Test scenarios:
- **Config → State → Lock lifecycle**: Load config, initialize the pipeline, and acquire and release locks. Verify that state transitions use the configured timeouts and retry limits.
- **Concurrent dispatcher safety**: Simulate two dispatchers trying to acquire the same lock. Verify that only one acquires the lock and the other exits cleanly. Test stale lock detection with dead PIDs.
- **State machine full path**: walk a task through every state transition (pending → implementing → test_fixing → pr_open → reviewed → fixing → reviewed → merging → completed) with mocked agents. Verify state.json is correct at each step.
- **Crash recovery**: kill mid-state (corrupt state.json with partial write, leave orphan lock files, leave state stuck in `merging`). Verify dispatcher recovers gracefully on next tick.
- **Config edge cases**: Test malformed config files with missing `=`, extra whitespace, non-AUTOPILOT_ lines, duplicate keys, or empty values. Test conflicting values when both `autopilot.conf` and `.autopilot/config.conf` exist.
- **Task parsing edge cases**: Test an empty tasks file, a file with only comments, gaps in task numbers, and a file that mixes `## Task N` and `### PR N` formats.
- **Lock file races**: Acquire the lock and verify that the lock file contains the PID. Write a dead PID to simulate a stale lock. Verify that the next attempt detects and takes over the stale lock.
- **Log rotation**: write more than `AUTOPILOT_MAX_LOG_LINES` entries, verify rotation truncates correctly without losing the most recent entries.
- **Metrics integrity**: Run multiple phases. Verify that the CSV has the expected columns, no missing rows, and no negative timing values.
- **Reviewer dedup**: Post a review and verify that reviewed.json records the SHA. Run the review again on the same SHA and verify that the reviewer posts no duplicate comment.
- **Clean-review skip**: Have all reviewers return the "no issues" sentinel. Verify that the state changes directly from reviewed to fixed.
- **Background test gate**: Verify that the test gate runs in a detached worktree and leaves the main working tree unchanged.

## Task 30: Increase spec review timeout and run async

Bump `AUTOPILOT_TIMEOUT_SPEC_REVIEW` default from 300s to 1200s. Run spec review asynchronously — spawn it in the background so it doesn't block the dispatcher's main loop. Log the background PID and check for completion on subsequent ticks. Also increase `MAX_SPEC_BYTES` so the plan document isn't truncated from 40KB to 8KB (use 50000). Update `tests/test_spec_review.bats` to cover the async execution path and the new defaults.

## Task 31: Auto-detect claude binary location in plist PATH

The launchd plist template (`plists/com.autopilot.agent.plist`) hardcodes PATH to `__AUTOPILOT_BIN_DIR__:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin`. When `claude` is installed to `~/.local/bin` (the default `make install` location), launchd agents fail with exit code 127 because that directory isn't in PATH.

Fix `bin/autopilot-schedule` so that `_substitute_plist()` auto-detects the directory containing the `claude` binary (via `command -v "${AUTOPILOT_CLAUDE_CMD:-claude}"`) and includes it in the plist PATH. If `AUTOPILOT_CLAUDE_CMD` is an absolute path, extract its directory. If it's a bare command name, resolve it via `command -v`. Add the resolved directory to the plist PATH (after `__AUTOPILOT_BIN_DIR__`, before `/opt/homebrew/bin`). Also add `$HOME/.local/bin` as a fallback if it exists and isn't already in the PATH. Update the plist template to use a new `__CLAUDE_BIN_DIR__` placeholder. Write tests in `tests/test_launchd.bats` covering: claude in `~/.local/bin`, claude in `/opt/homebrew/bin` (no extra dir needed), absolute `AUTOPILOT_CLAUDE_CMD` path, bare command name resolved via PATH.

## Task 32: Preflight check validates launchd PATH consistency

The preflight check in `lib/preflight.sh` validates that `claude` is on PATH via `command -v`, but this only checks the current shell's PATH. When running under launchd, the PATH is different (hardcoded in the plist), so preflight can pass interactively but fail under launchd.

Add a new preflight check: if a launchd plist exists for the current project (check `~/Library/LaunchAgents/com.*.plist` files whose `WorkingDirectory` matches the project dir), parse its PATH value and verify that `claude`, `gh`, `jq`, `git`, and `timeout` are all findable under that PATH. Log a WARNING (not CRITICAL) if any dependency is missing from the launchd PATH, with a message like: `"claude found at /Users/x/.local/bin/claude but this directory is not in the launchd plist PATH — launchd agents will fail. Run 'autopilot-schedule' to regenerate plists."` Write tests in `tests/test_preflight.bats`.

## Task 33: Fix retry guard bypass in merger error path

**Bug:** When `_handle_merger_result()` in `lib/dispatch-handlers.sh` hits the `*` (error/default) case, it calls `increment_retry` + `update_status "reviewed"` directly — bypassing the MAX_RETRIES guard in `_retry_or_diagnose()`. This causes infinite retry loops: merger approves, squash-merge fails, retry_count increments past the limit (observed reaching 8/5 in production), status resets to `reviewed`, fixer runs with nothing to fix, tests pass, goes back to `fixed`, merger approves again, squash-merge fails again, forever.

**Root cause:** The coder and fixer error paths correctly call `_retry_or_diagnose()` (which checks `retry_count >= max_retries` before incrementing). But `_handle_merger_result`'s `*` case and three crash-recovery paths (`_handle_implementing`, `_handle_fixing`, `_handle_merging`) call `increment_retry` directly without checking the guard.

**Fix:**
1. In `_handle_merger_result()` `*` case: replace `increment_retry "$project_dir"` + `update_status "$project_dir" "reviewed"` with a call to `_retry_or_diagnose "$project_dir" "$task_number" "merging"`. This ensures the pipeline stops and runs diagnosis when MAX_RETRIES is exceeded.
2. In the crash recovery code in `_handle_implementing()`, replace `increment_retry` and `update_status "pending"` with `_retry_or_diagnose "$project_dir" "$task_number" "implementing"`.
3. In the crash recovery code in `_handle_fixing()`, replace `increment_retry` and `update_status "reviewed"` with `_retry_or_diagnose "$project_dir" "$task_number" "fixing"`.
4. In the crash recovery code in `_handle_merging()`, replace `increment_retry` and `update_status "reviewed"` with `_retry_or_diagnose "$project_dir" "$task_number" "merging"`.
5. Verify that `_retry_or_diagnose` works for calls from all these phases. If it assumes that calls always come from one phase, you may need to adjust a parameter.
6. Write tests in `tests/test_dispatcher.bats` covering: merger error with retry_count < max → retries, merger error with retry_count >= max → calls diagnosis and stops, crash recovery with retry_count >= max → calls diagnosis and stops.

## Task 34: Mock `gh` and `claude` test harness for integration tests

Create reusable mock scripts in `tests/fixtures/bin/` that shadow the real `gh` and `claude` binaries when prepended to PATH.

**`tests/fixtures/bin/gh`**: A bash script that pattern-matches on subcommands and returns configurable responses. Behavior is controlled via env vars and fixture files:
- `GH_MOCK_DIR` — directory containing response fixtures (JSON files).
- `gh pr create` → reads `$GH_MOCK_DIR/pr-create-response.txt`. By default, it echoes `https://github.com/test/repo/pull/1`. It records the call arguments in `$GH_MOCK_DIR/pr-create-calls.log` for test assertions.
- `gh pr view` → reads `$GH_MOCK_DIR/pr-view.json` so tests can set the mergeable status, state, and other fields.
- `gh pr list` → reads `$GH_MOCK_DIR/pr-list.json` (default: empty array `[]`).
- `gh pr merge` → echoes "merged" and records the call in `$GH_MOCK_DIR/pr-merge-calls.log`.
- `gh pr diff` → reads `$GH_MOCK_DIR/pr-diff.txt`.
- `gh api` → reads `$GH_MOCK_DIR/api-response.json`.
- `GH_MOCK_EXIT` — overrides the exit code for any command so tests can simulate failures.
- Log every call with all its arguments to `$GH_MOCK_DIR/gh-calls.log` for debugging.

**`tests/fixtures/bin/claude`**: Write a bash script that simulates a coder agent. Use environment variables to control its behavior:
- `CLAUDE_MOCK_DIR` — directory containing behavior config.
- By default, the mock sources `$CLAUDE_MOCK_DIR/actions.sh` so tests can specify which files to create, modify, and commit. If the actions file is missing, the mock creates one file and commits it.
- The mock writes JSON to stdout in Claude's `--output-format json` format: `{"result": "Task complete.", "session_id": "mock-session-123"}`.
- `CLAUDE_MOCK_EXIT` — overrides the exit code.
- `CLAUDE_MOCK_NO_PUSH` — when this variable is set, the mock commits without pushing to simulate the bug from Task 38.

**`tests/fixtures/`**: Create default fixture files for common scenarios: `pr-view-clean.json` (mergeable, clean), `pr-view-conflicting.json` (conflicting), `pr-list-empty.json`, `pr-list-with-pr.json`.

Write `tests/test_mock_harness.bats` verifying: mock `gh` returns correct responses for each subcommand, call logging works, exit code override works, mock `claude` creates files and commits, mock `claude` respects `CLAUDE_MOCK_NO_PUSH`. No new dependencies — only bash, jq (already required), git, and file I/O.

## Task 35: New-project deployment smoke test

Using the mock harness from Task 41, test the full "deploy autopilot to a new project" flow.

Create `tests/test_deploy_smoke.bats`:

1. **Setup**: Create a temp git repo with a minimal `tasks.md` (one trivial task), a `CLAUDE.md`, and an `autopilot.conf` with `AUTOPILOT_CLAUDE_FLAGS=--dangerously-skip-permissions` and `AUTOPILOT_REPO=test/repo`. Initialize `.autopilot/` state.

2. **Plist generation**: Run `autopilot-schedule` against the temp project. Verify:
   - Generated dispatcher plist has correct PATH (includes `~/.local/bin`).
   - The generated reviewer plist passes no extra positional arguments. In particular, it does NOT pass the account number as argument 2.
   - Both plists set `CLAUDE_CONFIG_DIR` in EnvironmentVariables.
   - `WorkingDirectory` points to the project.

3. **Preflight**: Source the libraries and run `run_preflight` against the temporary project with mock `gh` and `claude` on PATH. Verify that the check passes.

4. **Reviewer skip**: Set state to `pending`. Run the reviewer entry point logic. Verify it exits cleanly with "not pr_open — skipping" (not trying to review a phantom PR).

5. **Argument rejection**: Run `autopilot-review /path/to/project 2` with the extra positional argument. Once Task 36 is implemented, verify that the command prints usage and exits with a nonzero status.

These tests verify that Tasks 31-36 work together end-to-end.

## Task 36: Full dispatcher cycle integration test

Using the mock harness from Task 41, test the full dispatcher state machine cycle.

Create `tests/test_dispatcher_cycle.bats`:

1. **Happy path — pending to pr_open**: State is `pending`, task 1. Mock `claude` creates a file and commits (but does NOT push — simulating the common coder behavior). Run one dispatcher tick. Verify: dispatcher detects local commits, pushes via mock `git push`, creates PR via mock `gh pr create`, state advances to `pr_open`, `pr_number` is written to state.

2. **Stale branch recovery**: Leave the temporary repo checked out on `autopilot/task-1`. Reset the state to `pending`. Run one dispatcher tick. Verify that the dispatcher checks out main, deletes and recreates the stale branch, and spawns the coder. Verify that the state changes to `implementing`.

3. **Coder timeout recovery**: Mock `claude` with `CLAUDE_MOCK_EXIT=124` (timeout). Verify: dispatcher increments retry count, state goes back to `pending`, any local commits are preserved (not lost).

4. **Coder crash recovery**: Mock `claude` with `CLAUDE_MOCK_EXIT=1`. Verify that the dispatcher increments the retry count and resets the state to `pending`.

5. **Full cycle to merge**: Walk through pending→implementing→pr_open→reviewed→merging→completed with mocked agents at each step. Verify state.json is correct at each transition. Verify metrics CSV has a row for the completed task.

Tests validate Tasks 37-38 and the core state machine with realistic agent behavior.

## Task 37: Squash-merge rebase integration test

Using the mock harness from Task 41, test the auto-rebase behavior after squash merges.

Create `tests/test_rebase_cycle.bats`:

1. **Setup**: Create a temp repo. Simulate Task 1 completion: create `autopilot/task-1` branch with a commit, squash-merge it to main (creating a different SHA than the original commit). Create `autopilot/task-2` branch from pre-merge main (so it contains the original Task 1 commit, not the squash). Add a Task 2 commit on top.

2. **Conflict detection**: Set mock `gh pr view` to return `{"mergeable": "CONFLICTING", "mergeStateStatus": "DIRTY"}`. Run the merger/pre-merge logic. Verify: dispatcher detects the conflict BEFORE calling the merger agent.

3. **Auto-rebase succeeds**: The conflict from step 2 should resolve automatically because the changes are the same but the SHAs differ. Verify that `rebase_task_branch()` successfully runs `git rebase origin/main` and force-pushes the rebased branch. After the rebase, mock `gh pr view` returns `CLEAN`. Verify that the state changes to merging.

4. **Auto-rebase fails**: Create a scenario with a real conflict (Task 2 modifies a line that the squash-merge also modified differently). Verify: rebase is attempted, fails, `git rebase --abort` is called, fixer is spawned with a hint about the rebase conflict.

5. **No rebase needed**: Have mock `gh pr view` return `CLEAN` from the start. Verify that the merger runs without a rebase attempt.

Tests validate Task 40 end-to-end.

## Task 38: Document launchd PATH requirements

Update `docs/getting-started.md`, `docs/configuration.md`, and `README.md` to document the launchd PATH issue clearly:

1. In getting-started.md, add a "Claude Binary Location" subsection under "Schedule the Pipeline". Explain that launchd agents don't inherit the shell PATH from `~/.zshrc`. Document both solutions. Users can re-run `autopilot-schedule`, which now detects claude's location automatically (Task 31), or set `AUTOPILOT_CLAUDE_CMD` to an absolute path in `autopilot.conf`.

2. In configuration.md, add an example of the absolute path workaround to the `AUTOPILOT_CLAUDE_CMD` entry: `AUTOPILOT_CLAUDE_CMD="/Users/you/.local/bin/claude"`.

3. In the troubleshooting section of README.md, add a "launchd: exit code 127" entry explaining the PATH mismatch and how to fix it.

4. In examples/autopilot.conf, add a commented example for `AUTOPILOT_CLAUDE_CMD` with a note about launchd PATH.

## Task 39: Add `~/.local/bin` to existing plist template fallback PATH

As a belt-and-suspenders fix alongside Task 31's auto-detection: update the plist template `plists/com.autopilot.agent.plist` to include `__HOME__/.local/bin` in the default PATH string (between `__AUTOPILOT_BIN_DIR__` and `/opt/homebrew/bin`). The `__HOME__` placeholder should already be substituted by `_substitute_plist()` — verify this and add it if missing. This ensures that even if auto-detection fails or the user manually creates plists, `~/.local/bin` is always searched. Write a test in `tests/test_launchd.bats` verifying the generated plist PATH includes `~/.local/bin`.

## Task 40: Document multi-account setup for dispatcher and reviewer

Autopilot uses separate Claude Code config directories so the dispatcher (coder/fixer) and reviewer run under different accounts. This prevents the agents from competing for the same rate limit and keeps billing separate. The setup is currently undocumented.

1. In `docs/getting-started.md`, add a section "Multi-Account Setup" explaining why two accounts are needed. The dispatcher starts the coder/fixer on account 1, and the reviewer runs on account 2. They often run concurrently. Explain how `CLAUDE_CONFIG_DIR` works. Each account has its own `~/.claude-accountN/` with separate settings.json, API keys, and session state. Describe how `bin/autopilot-schedule` assigns accounts to launchd agents using the account number argument (arg 3 of the entry point scripts).

2. In `docs/configuration.md`, document the account number parameter for `bin/autopilot-dispatch` and `bin/autopilot-review`. It is the second positional argument, after the project directory. Explain that the account number maps to `CLAUDE_CONFIG_DIR=~/.claude-account{N}` and that each agent's plist sets this environment variable. If `AUTOPILOT_REVIEWER_CONFIG_DIR` exists, document it. Otherwise, explain how the reviewer uses a different account from the dispatcher.

3. In `README.md`, add a brief note in the quick-start section that autopilot works best with two Claude accounts and link to the multi-account docs.

4. In `examples/autopilot.conf`, add commented examples showing account-related config if any exist.

5. Verify that the launchd plist template sets `CLAUDE_CONFIG_DIR` to the `__ACCOUNT_CONFIG_DIR__` placeholder or its equivalent. If the setting is missing, add it and update `_substitute_plist()` in `bin/autopilot-schedule` to replace the placeholder based on the account number argument.

## Task 41: Fix autopilot-review arg parsing — account number vs PR number collision

**Bug:** `bin/autopilot-review` treats its second positional argument as a PR number for standalone review mode. But when launched from launchd, the plist passes the account number as arg 2 (e.g., `autopilot-review /path/to/project 2`). This causes the reviewer to attempt reviewing a nonexistent PR every 15 seconds, flooding the log with errors and hitting the GitHub API repeatedly.

**Root cause:** The entry points were designed for interactive use, where arg 2 specifies the PR number for standalone review. The launchd plists use the devops `reviewer-cron.sh` convention, where arg 2 specifies the account number. The autopilot entry points get `CLAUDE_CONFIG_DIR` from the environment and don't need an account number argument. `autopilot-review` can't distinguish an account number from a PR number.

**Fix:**
1. In `bin/autopilot-review`, remove the positional PR number argument. Use a flag for standalone review, as in `autopilot-review /path/to/project --pr 42` (or `--pr-number 42`). Reject any unexpected positional argument after the project directory with an error message.
2. If the caller supplies more than 1 positional argument, print usage and exit with an error.
3. Update `bin/autopilot-dispatch` to reject unexpected positional arguments after the project directory.
4. Update `bin/autopilot-schedule` plist generation to NOT pass an account number argument to either entry point (account is handled via `CLAUDE_CONFIG_DIR` env var in the plist).
5. Update docs and README examples that show standalone review usage.
6. Write tests in `tests/test_review_entry.bats` that verify the reviewer accepts a PR number supplied by flag, rejects a bare positional PR number, rejects extra positional arguments, and runs in cron mode with no extra arguments.

## Task 42: Dispatcher stale-branch reset must handle checked-out branch

**Bug:** The dispatcher detects a "stale branch" when the task branch exists but the task state is `pending`. It tries to delete and recreate the branch. If the working tree is on that branch (`git branch` shows `* autopilot/task-N`), Git refuses to delete it. Every 15 seconds, the dispatcher detects the same "stale branch", fails to recreate it, and logs errors.

**Fix:**
1. In the stale branch reset logic (in `lib/dispatch-helpers.sh` or wherever `_reset_stale_branch` / stale branch handling lives), before deleting the branch, check if it's the current branch (`git rev-parse --abbrev-ref HEAD`). If so, `git checkout main` first.
2. After checking out main, delete the stale branch and recreate it.
3. Add a guard: if branch deletion fails, log a clear error and don't attempt branch creation (currently it deletes, fails to create, and the error message is confusing).
4. If `main` is unavailable (e.g., the default branch is `master`), use `git symbolic-ref refs/remotes/origin/HEAD` to find the default branch.
5. In `tests/test_git_ops.bats` or `tests/test_dispatcher.bats`, test the reset both when the stale branch is checked out and when it isn't. Test how the dispatcher responds when branch deletion fails.

**Note:** A hotfix for this bug has already been applied directly to `lib/git-ops.sh` on main (commit `fea5c45`). The `delete_task_branch()` function now checks if the branch is currently checked out and runs `git checkout "$target"` before deleting. Your job is to verify the hotfix is correct, add the additional guards described above (deletion failure handling, default branch detection), and write the tests.

## Task 43: Address orphaned review feedback from Task 41 (PR #45)

**Context:** PR #45 (Task 41: fix autopilot-review arg parsing) merged before all reviewers finished. The design and general reviewers posted valid findings after the merge. Address those findings.

**Fixes needed:**

1. **Add numeric validation on `--pr` value** (`bin/autopilot-review`, `_handle_extra_flag`):
   After `PR_NUMBER_ARG="$2"`, add: `[[ "$PR_NUMBER_ARG" =~ ^[0-9]+$ ]] || { echo "Error: PR number must be a positive integer, got '$PR_NUMBER_ARG'" >&2; _usage >&2; exit 1; }`. Currently `--pr abc` or `--pr --help` silently passes garbage downstream.

2. **Initialize `EXTRA_FLAG_SHIFT` before callback** (`lib/entry-common.sh`, `parse_base_args`):
   Set `EXTRA_FLAG_SHIFT=0` before calling `_handle_extra_flag`. Add a guard after: `[[ "$EXTRA_FLAG_SHIFT" -gt 0 ]]` or log a BUG message. Prevents cryptic "unbound variable" crash if a future flag handler forgets to set it.

3. **Strengthen `--pr` flag test assertions** (`tests/test_review_entry.bats`):
   The `--pr` tests only check exit code 0. They should also assert that the mock `gh` was called with the correct PR number (42, not the cron-mode PR 10 from state). Check `$GH_MOCK_DIR/gh-calls.log` for the expected PR number in the args.

4. **Fix usage synopsis** (`bin/autopilot-review`, `_usage`):
   Change `Usage: autopilot-review [OPTIONS] PROJECT_DIR` to match the examples which show options-last. Use `Usage: autopilot-review [PROJECT_DIR] [OPTIONS]` or indicate they're freely intermixed. Mark `PROJECT_DIR` as optional (defaults to `.`).

Write tests for the numeric validation: `--pr foo` exits non-zero, `--pr ""` exits non-zero, `--pr 42` works, `--pr` with no value exits non-zero.

## Task 44: Performance — model config, parallel tests, parallel lint

**Goal:** Reduce pipeline cycle time by setting the model explicitly and running tests and lint in parallel.

**Part 1: `AUTOPILOT_CLAUDE_MODEL` config variable.**
1. Add `AUTOPILOT_CLAUDE_MODEL` to `_AUTOPILOT_KNOWN_VARS` in `lib/config.sh`.
2. Set its default to `"opus"` in `_set_defaults()`.
3. In `_build_base_cmd_args()` in `lib/claude.sh`: if `AUTOPILOT_CLAUDE_MODEL` is non-empty, append `"--model" "$AUTOPILOT_CLAUDE_MODEL"` to the command array.
4. Update `examples/autopilot.conf` with a commented example: `#AUTOPILOT_CLAUDE_MODEL="opus"`.
5. Write tests in `tests/test_claude.bats` that verify the command includes the model flag when the model is set and omits it when the value is empty. Verify that the environment variable overrides the model setting.

**Part 2: Parallel bats tests with `--jobs`.**
1. Add `parallel` to the preflight dependency check in `lib/preflight.sh`. Show `brew install parallel` as the installation hint.
2. Change the Makefile `test` target from `bats tests/` to `bats --jobs 10 tests/`. The Mac Mini M4 has 10 cores.
3. Write a test in `tests/test_smoke.bats` or `tests/test_preflight.bats` that verifies `parallel` is available.

**Part 3: Run lint and tests in parallel in the Makefile.**
1. Add a new `check` target to the Makefile that runs `make lint` and `make test` in parallel using background processes:
   ```makefile
   check:
   	@make lint & lint_pid=$$!; make test & test_pid=$$!; \
   	wait $$lint_pid; lint_rc=$$?; wait $$test_pid; test_rc=$$?; \
   	exit $$(( lint_rc + test_rc ))
   ```
2. Update any documentation or references that mention running lint and test separately to use `make check` instead.

## Task 45: Parallel test gate and reviewer submission

**Goal:** After the coder finishes, the pipeline currently runs the test gate synchronously, THEN transitions to `pr_open`, THEN the reviewer cron picks it up on the next tick. Since reviews go to the Claude API (not local CPU), they can run concurrently with the local test gate.

**Changes:**

**Part 1: Run the test gate in the background.** `run_test_gate_background()` in `lib/testgate.sh` creates a worktree, runs tests in the background, and writes the result to a file. The pipeline never calls it. Update the pipeline to use it.
1. In `_handle_coder_result()` in `lib/dispatch-handlers.sh`: after pushing the branch and creating the PR, call `run_test_gate_background` instead of `run_test_gate`. Store the background PID in state.
2. Switch to `pr_open` immediately, without waiting for the test gate to finish.
3. Update `_handle_pr_open()`, which currently does nothing, to read the result file and check whether the background test gate has finished. If the gate failed, switch to `test_fixing`. If it passed or is still running, stay in `pr_open`.

**Part 2: Trigger the reviewer immediately on pr_open.** Waiting for the reviewer cron to poll adds 15-60s. After switching to `pr_open`, start the reviewer in the background.
1. In `_handle_coder_result()`, after `update_status "pr_open"`, start `reviewer-cron.sh "$project_dir" "$AUTOPILOT_REVIEWER_ACCOUNT"` as a background process with a 3-second delay. Keep the reviewer cron as a fallback.
2. The same approach in devops (PR #79) saves 30-60s per task.

**Part 3: Independent failure handling.** Run lint, tests, and reviews independently. A failure in one must not cancel the others.
1. If lint fails, tests still run. If tests fail, reviews still run. Each posts its own result.
2. The fixer receives ALL feedback (lint errors + test failures + review comments) and addresses everything in one pass.
3. Write tests verifying: background test gate runs concurrently with reviewer, test gate failure after review still triggers `test_fixing`, test gate pass with clean reviews skips fixer, reviewer triggered immediately on pr_open (not waiting for cron).

## Task 46: Skip redundant merger tests

**Bug:** The merger reruns the full test suite on the PR branch seconds after the fixer verified that the tests passed on the same HEAD. No one pushes to the branch between those steps. The duplicate run costs ~3 minutes per task.

**Reference:** Devops PR #80 fixed this same issue.

**Fix:**
1. In the merger code (likely `_handle_fixed` or `run_merger` in `lib/merger.sh`), check whether the fixer's post-fix verification passed on the current branch HEAD. If it did, skip the merger's test run.
2. Use the existing `is_sha_verified()` / `read_hook_sha_flag()` mechanism from `lib/testgate.sh` — if the SHA matches, tests have already passed.
3. If the SHA doesn't match (e.g., someone pushed to the branch between fixer and merger), run tests as normal.
4. Write tests covering: SHA matches → skip tests, SHA doesn't match → run tests, no SHA flag → run tests.

## Task 47: Finalize lock to prevent double-advancing after merge

**Bug:** Two dispatcher ticks can enter `_handle_merged()` concurrently. While the first tick waits 5-15s for Claude to generate a summary, a second tick can enter `_handle_merged` and call `advance_task()`. The two ticks advance `current_task` twice, leaving the coder for the skipped task running without a corresponding active task.

**Reference:** Devops PR #66 fixed this with `acquire_lock "finalize"` in `_finalize_merged_task` and an `advance_task` guard that only allows advancement from the `merged` status.

**Fix:**
1. In `_handle_merged()` in `lib/dispatch-handlers.sh`, acquire a `finalize` lock before doing any work. Release it at the end or through a trap.
2. Add a guard in the task advancement logic: only increment `current_task` if `status` is still `merged`. If another tick already advanced it, log a warning and return early.
3. Write tests covering: concurrent tick simulation (second tick sees status already changed), lock prevents double-entry, lock released on error.

## Task 48: Pull main after merge before next task

**Bug:** After a PR merges, `_handle_merged()` advances the task number and sets the status to `pending` without pulling the latest main. The next task branches from a version of main that lacks the changes from the merged PR. Merge conflicts accumulate with each successive task.

**Fix:**
1. In `_handle_merged()` or a new `_finalize_merged_task` helper, run `git checkout main && git pull --ff-only origin main` after advancing the task. This updates the working tree with all merged changes before the pipeline creates the next task branch.
2. If the pull fails (e.g., because of a network issue), log a warning and continue. The next call to `_handle_pending` will try to create the branch from the current local main. The preflight check will detect a dirty working tree.
3. Write tests covering: main is pulled after merge, pull failure is non-fatal, next task branches from up-to-date main.

## Task 49: Spec review must work without AUTOPILOT_CONTEXT_FILES

**Problem:** The spec compliance review (every 5th task) silently skips because `_get_spec_file()` in `lib/spec-review.sh` relies on `AUTOPILOT_CONTEXT_FILES` being configured. When it's empty (the default), the review logs `"No spec file found in context files — skipping"` and does nothing. This has been broken since task 30 — the review triggers but never runs.

**Principle:** The pipeline should run without configuration. The spec review should detect the spec automatically, just as `detect_tasks_file()` detects the tasks file.

**Fix:** Make `_get_spec_file()` fall back to the tasks file when no context files are configured.

**Implementation:**
1. In `_get_spec_file()` (`lib/spec-review.sh` line 73-76): after checking `parse_context_files()`, fall back to `detect_tasks_file "$project_dir"` if the result is empty. The tasks file IS the spec — it describes what each task should build, and the spec review checks whether merged PRs actually did that.
2. Log the spec file path and source using `"SPEC_REVIEW: using <path> as spec (source: context-files|tasks-file)"`.
3. In `tests/test_spec_review.bats`, verify that the review uses the first configured context file. If no context files are configured, it should use the tasks file. If neither source is available, it should log a warning and skip the review.

## Task 50: Fix merger verdict parsing word boundary

**Bug:** In `lib/merger.sh`, the merger extracts its decision with `=~ VERDICT:[[:space:]]*(APPROVE|REJECT)`. The regex requires the `VERDICT:` prefix but doesn't enforce word boundaries around APPROVE or REJECT. Words like "rejection", "rejected", or "disapproval" near a VERDICT line could cause a false match.

**Reference:** Devops PR #92 fixed this exact bug — `grep -oiE '(APPROVE|REJECT)'` matched "reject" inside "rejection", flipping APPROVE verdicts to REJECT with `tail -1`.

**Fix:**
1. In `lib/merger.sh`, enforce word boundaries in the verdict regex to prevent substring matches. Use `=~ VERDICT:[[:space:]]*(APPROVE|REJECT)[[:space:]]*$` (anchored to the end of the line) or `=~ VERDICT:[[:space:]]*(APPROVE|REJECT)[^A-Z]`.
2. If the parser finds no valid VERDICT line, log a warning and default to REJECT.
3. Write tests covering: "VERDICT: APPROVE" → approve, "VERDICT: REJECT" → reject, review text containing "rejection" doesn't false-match, "VERDICT:APPROVE" (no space) still works, missing VERDICT line → reject.

## Task 51: Pipeline owns push and PR creation — not the coder


**Design change:** The coder prompt currently tells the agent to push commits and create PRs. These operations cost the agent time and tokens, and the pipeline can perform them deterministically in seconds. Agents sometimes skip the push or PR creation because they time out, run out of turns, or encounter conflicting CLAUDE.md instructions. Those failures led to a hotfix that added a fallback in `_handle_coder_result`.

The fix is to make the pipeline the primary owner of push + PR creation, not a fallback. The coder's only job is: write code and commit.

**Changes:**
1. In `_handle_coder_result()` in `lib/dispatch-handlers.sh`: after the coder exits successfully, the pipeline ALWAYS pushes the branch and creates a PR (using `push_branch` and `create_task_pr` from `lib/git-ops.sh`). Remove the "fallback" framing — this is the primary path. If a PR already exists (coder created one), detect it with `detect_task_pr` and skip creation.
2. Update `prompts/implement.md`: remove all instructions about `git push`, `gh pr create`, and PR creation. The coder should commit frequently but never push or create PRs. Add a clear note: "Do NOT push to the remote or create pull requests — the pipeline handles this automatically."
3. Similarly update `prompts/fix-and-merge.md` and `prompts/fix-tests.md`: remove push/PR instructions from fixer prompts.
4. In `_handle_coder_result()`: generate a proper PR title using `_extract_pr_title` (commit message fallback) and PR body using `generate_pr_body` (diff-based summary via Claude). The PR body generation is already implemented in `lib/git-ops.sh`.
5. In `tests/test_dispatcher.bats`, verify that the pipeline pushes the branch and creates a PR when the coder only commits. If the coder already pushed, the pipeline should detect the existing branch and create the PR. If the coder already created a PR, the pipeline should detect it and skip creation. Verify that the pipeline retries when the push fails or the coder makes no commits.

## Task 52: Tests for stale branch reset hotfix (delete_task_branch checkout-first)

**Context:** A hotfix was applied directly to `lib/git-ops.sh` (commit `fea5c45`) to fix a bug where `delete_task_branch()` failed silently when the task branch was currently checked out. The fix adds a check: if `git rev-parse --abbrev-ref HEAD` matches the branch being deleted, it runs `git checkout "$target"` first.

**Your job:**
1. Read the current `delete_task_branch()` in `lib/git-ops.sh` and verify the hotfix is correct.
2. Write tests in `tests/test_git_ops.bats` covering:
   - Delete a task branch that is NOT currently checked out → succeeds normally.
   - Delete a task branch that IS currently checked out → switches to target branch first, then deletes successfully.
   - After the function deletes a previously checked-out branch, the working tree is on the target branch and HEAD is attached.
   - If the target branch (`main`) doesn't exist locally, the function falls back to `git symbolic-ref refs/remotes/origin/HEAD` or handles the missing branch gracefully.
   - If branch deletion fails (e.g., because the branch doesn't exist), the function logs an error without crashing.
   - When the stale branch exists and is checked out, the dispatcher deletes it and recreates it from main. The coder can then proceed on the new branch.
3. Verify that `create_task_branch()` can recreate the branch after deletion, as it does when the dispatcher resets a stale branch.

## Task 53: PR title must use "Task N: title" from tasks.md

**Bug:** When the dispatcher fallback or the coder creates a PR, `_extract_pr_title()` uses the first commit message as the title. The result is a title like "feat: add client config parsing..." instead of "Task 4: Client configuration parsing", which matches the tasks.md header.

Consistent PR titles are important for tracking — every PR should be identifiable as belonging to a specific task at a glance.

**Fix:**
1. Add `build_pr_title()` to `lib/git-ops.sh`. The helper takes a project directory and task number, reads the tasks file, extracts the `## Task N: <title>` header line, and returns `"Task N: <title>"`.
2. In `_handle_coder_result()` (and wherever PRs are created by the pipeline): use `build_pr_title` as the primary title source. Only fall back to `_extract_pr_title` (commit message) if the tasks file header can't be parsed.
3. Update `create_task_pr()` to accept an optional title override. If the caller omits the override, use `build_pr_title`.
4. In `tests/test_git_ops.bats`, test title extraction from a tasks.md header, including a title with special characters. Verify that a missing header causes the pipeline to use the commit message. Test the case where the task number is missing from the file.

## Task 54: Pipeline must retry when PR is closed without merging

**Bug:** When the merger closes a PR without merging (or the PR is closed externally), the pipeline advances `current_task` to the next number. This skips the task entirely — its code never lands on main. Observed in production: buildbanner PR #4 was closed (not merged), pipeline advanced to Task 5, Task 4's work was lost.

**Root cause:** The state machine transitions from `merging` to `pending` with `current_task` incremented, regardless of whether the merge actually succeeded. The `_handle_merger_result` APPROVE path calls `squash_merge_pr`, and if that fails, the error case increments retry (now fixed by Task 33). But if the PR is closed by the merger's REJECT verdict or externally, the pipeline may still advance.

**Fix:**
1. In the dispatcher's task-advancement logic: before incrementing `current_task`, verify that the PR was actually merged (check `gh pr view --json mergedAt` or `state=MERGED`). If the PR is closed but not merged, do NOT advance — reset to `pending` with the same task number so it retries from scratch.
2. Add a `_verify_pr_merged()` helper that checks the PR's merge status via `gh pr view`.
3. In the `merged` state handler: verify the PR is truly merged before advancing. If not, log an error and reset to `pending`.
4. Handle edge cases: PR deleted, PR reopened, network failure during verification.
5. Write tests in `tests/test_dispatcher.bats` to verify that the dispatcher advances when the PR is merged and retries the same task when the PR is closed but unmerged. Verify that the dispatcher does not advance when the PR is still open or the gh API fails.

## Task 55: delete_task_branch must handle dirty working tree

**Bug:** `delete_task_branch()` in `lib/git-ops.sh` checks out the target branch before deleting the current branch. If the working tree has uncommitted changes (e.g., a `package-lock.json` modified by `npm install`), `git checkout main` fails with "Your local changes would be overwritten." The `|| true` expression ignores the error. The task branch remains checked out, so Git cannot delete it. The dispatcher repeatedly tries to delete the same branch.

In production, buildbanner's coder left a modified `package-lock.json`. As a result, `delete_task_branch` failed silently on every 15-second dispatcher tick.

**Fix:**
1. In `delete_task_branch()`: before `git checkout "$target"`, discard uncommitted changes on the task branch. Use `git checkout --force "$target"` instead of `git checkout "$target"`. The task branch is being deleted anyway — there's no reason to preserve uncommitted changes on it.
2. Run `git clean -fd` after the force checkout to remove untracked files that could interfere with work on the target branch.
3. If the force checkout still fails (e.g., target branch doesn't exist), log a clear error with the reason instead of silently continuing.
4. Write tests in `tests/test_git_ops.bats` for branch deletion with a clean working tree, a modified tracked file, and untracked files. Verify that the function logs the reason when the force checkout fails.

## Task 56: Auth failure detection with account fallback

**Problem:** The pipeline has no concept of "auth failure" vs "code failure." If a Claude account is logged out:
- **Dispatcher (account 1):** Coder/fixer spawns fail immediately. Pipeline burns through MAX_RETRIES in minutes, hits diagnosis (which also fails), and stops. All retries wasted.
- **Reviewer (account 2):** The reviewer launchd agent runs every 15 seconds. Every attempt fails. With no retry limit, the reviewer logs errors indefinitely while the pipeline remains in `pr_open`.
- **Both accounts down:** The pipeline stops making progress without clearly telling the operator why.

**Fix — three parts:**

**Part 1: Auth pre-check.** Add `check_claude_auth()` in `lib/claude.sh` to verify that the account is authenticated. Run a lightweight Claude command such as `claude --version` or `claude -p "echo ok" --max-turns 1`. Call the function before starting each coder, fixer, reviewer, or merger. If authentication fails, skip the launch and log the CRITICAL message `"Claude auth failed for account N — run /login for CLAUDE_CONFIG_DIR=~/.claude-accountN"`.

**Part 2: Reviewer retry limit.** Track reviewer retries separately from dispatcher retries. After `AUTOPILOT_MAX_REVIEWER_RETRIES` consecutive failures (default: 5), the reviewer should pause by creating a PAUSE file or setting a `reviewer_paused` flag in state.json. Log a CRITICAL message. Reset the counter after any successful review.

**Part 3: Account fallback.** If the primary account for an agent type fails authentication, try the other account. `AUTOPILOT_AUTH_FALLBACK` controls this behavior and defaults to `true`. The following rules apply when fallback is enabled.
- If account 1 (dispatcher) fails authentication, try account 2's `CLAUDE_CONFIG_DIR` when starting the coder or fixer.
- If account 2 (reviewer) fails authentication, try account 1's `CLAUDE_CONFIG_DIR` when starting the reviewer or merger.
- Log a WARNING when falling back: `"Account 1 auth failed — falling back to account 2 for coder spawn"`.
- If both accounts fail authentication, create a PAUSE file and log the CRITICAL message `"All Claude accounts failed auth — pipeline paused. Re-authenticate and remove PAUSE to resume."`.
- Set `AUTOPILOT_AUTH_FALLBACK=false` to disable fallback, for example if the accounts have different rate limits and you want each agent to use only its primary account.

**Implementation notes:**
- The account number → config dir mapping already exists (`CLAUDE_CONFIG_DIR=~/.claude-account{N}`). The fallback just needs to try the other number.
- The auth check should take less than 2 seconds. If `claude --version` doesn't require auth, use a minimal prompt instead.
- Write tests in `tests/test_claude.bats` for successful and failed auth checks, fallback to the other account, and fallback disabled by configuration. Verify that the pipeline pauses when both accounts fail authentication.

## Task 57: TIMER sub-step instrumentation for pipeline phases

**Goal:** Measure how long each key sub-step takes within a pipeline phase. The pipeline currently measures only the implementing, fixing, reviewing, and merging phases. It does not time individual operations such as preflight, branch setup, coder spawn, push, PR creation, and the test gate.

**Reference:** Devops PR #74 added sub-step timing with the `_timer_start` and `_timer_log` helpers.

**Implementation:**
1. Add `_timer_start()` and `_timer_log()` helper functions in `lib/state.sh` (or a new `lib/timer.sh`):
   - `_timer_start` stores the current time in a variable as seconds since the epoch.
   - `_timer_log "$project_dir" "$label"` logs `"TIMER: <label> (<N>s)"` using the elapsed time since `_timer_start`.
2. Instrument key sub-steps in `lib/dispatch-handlers.sh`:
   - `_handle_pending`: preflight, branch setup, coder spawn (wall time)
   - `_handle_coder_result`: push, PR creation, test gate
   - `_handle_reviewed`/`_handle_fixer_result`: fixer spawn, post-fix tests
   - `_handle_fixed`: pre-merge conflict check, merger spawn
   - `_handle_merger_result`: merge execution, summary generation
3. Format the log lines so `grep TIMER pipeline.log` shows the timing of every instrumented sub-step.
4. Write tests to verify that the timer helpers produce valid output and that timer log lines match the expected pattern.

## Task 58: Two-phase bats test strategy (fast rejection for fix cycles)

**Problem:** During fix cycles (fixer, test_fixing), the Stop hook runs `bats tests/` on every edit — a full suite run even when only a few tests are failing. On the LLM benchmark (1800+ tests), each full run takes ~3.7 minutes. A fixer making iterative fixes triggers 3-5 full runs, spending 10-15+ minutes on "did you fix it yet?" checks.

**Reference:** Devops PR #85 implemented this for pytest with `--lf` (last-failed) → `--ff` (failures-first) two-phase approach. Bats doesn't have `--lf` natively, so we need a custom mechanism.

**Goal:** Run only the tests that failed previously (~5s). If any still fail, block immediately. If all pass, run the full suite to catch regressions. Reduce test time for intermediate Stop hook runs from ~3.7m to ~5s.

**Implementation:**

1. **Track failed tests.** After each bats run, parse the TAP output to identify failed tests by file and test name. Write the results to `.pr-pipeline/.last-failed-tests` (one test file path per line). Clear the file when all tests pass.

2. **Two-phase runner in Stop hook (lib/hooks.sh).** Before running the full suite:
   - **Phase 1:** If `.last-failed-tests` exists and is non-empty, run `bats` only on the listed files (e.g., `bats tests/test_config.bats tests/test_state.bats`). If any test fails, exit immediately with a non-zero status and skip the full suite.
   - **Phase 2:** If all tests in Phase 1 pass, run the full suite with `bats tests/` to catch regressions. Use `--jobs` to run tests in parallel if available.
   - **No cache:** If `.last-failed-tests` is missing or empty, skip Phase 1 and run the full suite. This happens on the first run or after all tests pass.

3. **TAP output parsing.** Bats outputs TAP format: `not ok N description` for failures. Parse this to extract the test file. Since bats includes the file path in `--tap` output, use that. Alternatively, run with `--formatter tap` and grep for `not ok`.

4. **Integration with test gate and postfix.** The two-phase logic should be in a shared helper (e.g., `_run_bats_two_phase()` in `lib/hooks.sh` or `lib/testgate.sh`) that both the Stop hook and `run_test_gate` can call.

5. Write tests in `tests/test_hooks.bats` to verify that the Stop hook runs the full suite when there is no cache or all cached tests pass. Verify that the hook blocks immediately if a cached test still fails and clears the cache after a fully passing run.

## Task 59: Include file list in merger prompt to prevent false rejections on large diffs

**Problem:** When a PR's diff is large, the merger only sees a truncated portion. It can false-reject for "missing files" that are simply beyond the visible diff. Devops hit this repeatedly until PR #47 fixed it.

**Reference:** Devops PR #47.

**Fix:** Include a complete file list (with addition/deletion stats) **above** the diff in the merger prompt, so the merger always knows the full scope of the PR regardless of diff size.

**Implementation:**
1. Add a `_fetch_pr_file_list()` function in `lib/merger.sh` that runs `gh pr diff "$pr_number" --stat` (or `gh api repos/{owner}/{repo}/pulls/{pr_number}/files --jq '.[].filename'`) to get the full file list with stats.
2. In `build_merger_prompt()`, insert the file list section **before** the diff section. Format it as a simple list with `+/-` line counts so the merger can see what files changed and roughly how much.
3. Add a note in the prompt telling the merger: "The file list above is complete. The diff below may be truncated for large PRs. Do not reject for missing files if they appear in the file list."
4. Write tests in `tests/test_merger.bats` for file list generation and PRs with many files. Verify that the file list appears before the diff in the prompt.

## Task 60: Activate virtualenv in test gate for Python projects

**Problem:** When autopilot auto-detects `pytest` as the test command, it runs it via bare `bash -c` without activating the project's virtualenv. If `pytest` is only installed inside `.venv/`, the test gate fails with "command not found." Devops fixed this in PR #35.

**Reference:** Devops PR #35.

**Fix:** Detect `.venv/bin/activate` (or `venv/bin/activate`) and source it before running the test command.

**Implementation:**
1. Add a `_build_test_shell_cmd()` helper in `lib/testgate.sh` that wraps the test command with venv activation if a virtualenv is detected:
   - Check for `.venv/bin/activate` or `venv/bin/activate` in the project directory.
   - If the helper finds an activation script, prepend `source .venv/bin/activate &&` to the test command.
   - If the helper finds neither script, run the command unchanged.
2. Use this helper in `_run_test_cmd()` instead of bare `bash -c`.
3. Also append `--no-cov` to auto-detected `pytest` commands (when `AUTOPILOT_TEST_CMD` is not explicitly set). Coverage collection adds significant overhead for no benefit in the pipeline. Only apply this to auto-detected commands — if the user explicitly sets `AUTOPILOT_TEST_CMD=pytest`, respect their choice.
4. Write tests in `tests/test_testgate.bats` covering: venv detected and activated, no venv present, `--no-cov` appended to auto-detected pytest, `--no-cov` NOT appended to explicit `AUTOPILOT_TEST_CMD`.

## Task 61: Save coder output for fixer session resume

**Bug:** `_handle_pending()` in `dispatch-handlers.sh` runs `run_coder ... >/dev/null 2>&1`, which discards the coder's output. The fixer's `_resolve_session_id()` in `fixer.sh` looks for `logs/coder-task-N.json` to resume the coder's session, but the pipeline never writes that file. The fixer always starts a new session and spends ~$1.50 per fix cycle rereading context.

**Reference:** Devops PR #51 ensures the coder output JSON is saved so the fixer can extract the session ID.

**Fix:**
1. In `_handle_pending()`: capture the coder output file path from `run_coder` (which returns it via `_run_agent_with_hooks`). The output JSON is already written to `logs/coder-task-N.json` by the agent lifecycle helper — verify this is actually happening. If it's being suppressed by the `>/dev/null 2>&1`, redirect only stderr and let stdout (the output file path) be captured.
2. Verify that `_resolve_session_id()` in `fixer.sh` extracts `session_id` from the coder JSON.
3. Write tests to verify that the pipeline saves the coder's JSON output and the fixer finds the coder's session ID. Verify that the fixer starts a new session when the coder's JSON file is missing.

## Task 62: Wire up token usage recording in dispatch handlers

**Bug:** `record_claude_usage()` is implemented in `lib/metrics.sh` with full tests, but it's never called from `dispatch-handlers.sh`. The `token_usage.csv` file is always empty — no cost or token data is ever recorded.

**Fix:**
1. After each Claude agent completes (coder, fixer, merger), call `record_claude_usage "$project_dir" "$task_number" "$agent_label" "$output_json"` where `$output_json` is the path to the agent's output JSON file (e.g., `logs/coder-task-N.json`).
2. The output JSON contains `usage.input_tokens`, `usage.output_tokens`, `usage.cache_read_input_tokens`, `usage.cache_creation_input_tokens`, and `total_cost_usd` — `record_claude_usage` should extract these and append to `token_usage.csv`.
3. Also call it after reviewer Claude calls (in `review-runner.sh`) and spec review calls.
4. Write tests verifying: CSV row written after coder, CSV row written after fixer, CSV accumulates across tasks.

## Task 63: Post fixer and test-gate status comments on PR

**Problem:** The pipeline posts no status to the GitHub PR when the fixer finishes or the test gate fails. Anyone watching the PR cannot see pipeline activity, including whether tests passed, what the fixer changed, or why the pipeline is retrying.

**Fix:**
1. When the test gate fails in `_handle_coder_result` or `_handle_test_fixing`, post a PR comment with the last N lines of test output and the exit code.
2. After fixer completes (in `_handle_fixer_result`): post a comment listing the fixer's commits (`git log` between pre-fix and post-fix SHAs) and whether post-fix tests passed.
3. Post comments with `gh pr comment "$pr_number" --body "$comment"`. Use `AUTOPILOT_TIMEOUT_GH` as the API call timeout.
4. Limit each comment to 50 lines. Truncate test output to `AUTOPILOT_TEST_OUTPUT_TAIL` lines.
5. Write tests to verify that the pipeline posts comments after a test gate failure and a successful fixer run. Test comment truncation and verify that a gh API failure does not stop the pipeline.

## Task 64: Network failure circuit breaker — don't count network errors against retry budget

**Problem:** If GitHub is down or the network is unreliable, the pipeline uses all `MAX_RETRIES` attempts in ~75 seconds (one per 15-second tick). It then runs diagnosis, which makes another paid Claude call that also fails. The pipeline skips the task and loses its work. Network failures are transient and should not count against the retry budget.

**Fix:**
1. Add a `_is_network_error()` helper that checks for `gh` exit codes indicating network issues, git push or fetch failures with "Could not resolve host" or "Connection refused", and Claude CLI failures with connection errors.
2. In `_retry_or_diagnose()`, check for a network error before incrementing the retry counter. If a network error caused the failure, log a WARNING (`"Network error — not counting against retry budget"`) and return without incrementing the counter. The dispatcher retries on the next tick.
3. Add a separate `AUTOPILOT_MAX_NETWORK_RETRIES` (default: 20) counter to prevent infinite loops if the network is down for extended periods. After exhausting network retries, pause the pipeline (create PAUSE file) with a CRITICAL log.
4. Write tests to verify that network errors leave the retry counter unchanged and other errors increment it normally. Verify that the pipeline pauses when it exhausts its network retries.

## Task 65: Unpause BuildBanner pipeline and begin task processing

**Meta-task:** Once all prior autopilot tasks are complete and the pipeline is stable, unpause the BuildBanner pipeline at `/Users/alex/projects/buildbanner/buildbanner` and begin processing its task list. Verify:
1. BuildBanner's `.pr-pipeline/state.json` is in a clean state (status: pending, correct current_task).
2. BuildBanner's `tasks.md` (or implementation guide) exists and has remaining tasks.
3. Crontab/launchd entries for BuildBanner are configured and active.
4. Run a single dispatcher tick manually to verify that the dispatcher selects the correct task.

## Task 66: Improve test coverage for autopilot

**Goal:** Audit the existing bats test suite and add tests for missing coverage. Each `lib/*.sh` module should have a corresponding `tests/test_*.bats` file that tests the module's behavior beyond smoke tests.

**Implementation:**
1. Run `make test` and capture the current test count and any skipped tests.
2. For each `lib/*.sh` file, check whether the corresponding `tests/test_*.bats` file exists and count its tests. Identify modules with little or no coverage.
3. Prioritize coverage for the most critical paths: `dispatch-handlers.sh` (state machine transitions), `state.sh` (atomic writes, counter logic), `git-ops.sh` (branch creation/deletion, PR creation), `claude.sh` (command building, output parsing), `testgate.sh` (test detection, SHA verification).
4. Add tests for empty inputs, missing files, concurrent access, and error paths such as non-zero exit codes and missing dependencies.
5. Aim for at least one test for every public function in every `lib/*.sh` module. Test every error path that bad input or an external failure can trigger.
6. Run `make test` at the end and verify that all tests pass.

## Task 67: Profile bats test suite and optimize slow tests

**Goal:** Measure how long each test in the full bats suite takes. Identify the slowest tests and optimize them to reduce total runtime.

**Implementation:**
1. Run `bats --tap tests/ 2>&1 | ts -s '%.s'` (or equivalent) to get a timestamp for each test in the full suite. Alternatively, run `time bats tests/test_foo.bats` for each file to measure its execution time.
2. List test files in a table sorted by execution time, slowest first. Report the time for each test in the 5 slowest files.
3. Identify common causes of slowness: unnecessary subshell spawns, repeated `source` of heavy libs, real filesystem I/O that could use tmpfs, unnecessary `sleep` calls, tests that spawn actual Claude processes instead of mocking.
4. Share setup across tests with `setup_file()` instead of running `setup()` for each test. Stub expensive operations, reduce redundant file I/O, and run independent test files in parallel.
5. Re-run the suite after optimizations and report before/after timing comparison.
6. If total suite time exceeds 60 seconds, recommend further structural changes (test splitting, lazy loading, fixture caching).

## Task 68: Update documentation for Tasks 42–67

**Goal:** Update all documentation to describe the project's current behavior and capabilities. Compare the documentation with the code after Tasks 42–67. Correct inaccuracies and add missing information. Write a reference for users, not a changelog.

**Files to update:**

1. **`docs/autopilot-plan.md`** — Update only the sections of the design document that no longer match the code. Correct inaccurate diagrams, config values, directory listings, or component descriptions. Preserve the existing structure and prose. If the plan describes features that were never implemented, list them in a PR comment so they can be tracked. Leave that list out of the document.
2. **`docs/getting-started.md`** — Ensure prerequisites, installation steps, troubleshooting entries, and workflow descriptions match current behavior.
3. **`docs/configuration.md`** — Audit every `AUTOPILOT_*` variable in `lib/config.sh`. Document each with its default, description, and example. Remove any documented variables that no longer exist.
4. **`docs/task-format.md`** — Document the current task file detection, heading formats, PR title extraction, and any parsing behavior.
5. **`docs/architecture.md`** — Include all current states in the state machine diagram, including `test_fixing`. Give each module a one-line description, including `lib/timer.sh`, `lib/pr-comments.sh`, `lib/network-errors.sh`, and `lib/twophase.sh`.
6. **`README.md`** — Update the feature list, command descriptions, and quick-start instructions to match current capabilities.

**Process:** Compare each documentation file with the corresponding source code. Describe current behavior for a new user. Omit changelogs and lists of past bug fixes.

---

## Task 69: Log prompt size after coder and fixer complete

**Goal:** After the coder and fixer finish, log the approximate byte count of the prompt that was sent. Pure observability — no action taken, no truncation logic. This lets us spot context growth trends over time by grepping the pipeline log.

**Implementation:**
1. In `_handle_pending()`, after `run_coder` returns, log `"METRICS: coder prompt size ~<N> bytes (<N/4> est. tokens)"`. `<N>` is the byte count of the prompt string that `build_coder_prompt()` built.
2. In `_handle_reviewed()`, after `run_fixer` returns, log the fixer prompt size in the same format.
3. The prompt already exists before the Claude call. Use `${#prompt}` to get its byte length and log it alongside the existing METRICS lines.
4. Write a test that verifies `grep "METRICS: coder prompt size" pipeline.log` finds the log line.

## Task 70: Post consolidated performance table on PR after merge

**Goal:** After a PR merges, post a comment on the PR with a table summarizing performance across phases. Post the comment asynchronously so the next task can start immediately.

**Implementation:**
1. Add a `_post_performance_summary()` function in `lib/metrics.sh` (or `lib/dispatch-helpers.sh`) that:
   - Reads the coder, fixer, and merger output JSON files from `logs/` for the current task.
   - Extracts: wall time, API time, tool time, turns, token counts (input, output, cache read, cache create), and cost from each.
   - Reads phase timing from `phase_timing.csv` for the current task.
   - Includes a header line with the task description: `**Task 47: Finalize lock to prevent double-advancing after merge**`
   - Formats a Markdown table like this:

     ```
     **Task 47: Finalize lock to prevent double-advancing after merge**

     | Phase | Wall | API | Turns | Tokens In | Tokens Out | Cache Read | Cache Create | Retries | Cost |
     |-------|------|-----|-------|-----------|------------|------------|--------------|---------|------|
     | Coder | 900s | 318s | 69 | 71 | 15,528 | 4,436,946 | 69,202 | 0 | $3.04 |
     | Test gate | 45s | — | — | — | — | — | — | — | — |
     | Fixer | 634s | 205s | 45 | 83 | 12,340 | 4,412,000 | 1,200 | 0 | $3.11 |
     | Review | 170s | — | 5 | 250 | 3,685 | 70,020 | 13,784 | — | $0.55 |
     | Merger | 19s | 19s | 1 | 3 | 737 | 14,004 | 0 | 0 | $0.11 |
     | **Total** | **54m** | — | **120** | **407** | **32,290** | — | — | **0** | **$6.81** |
     ```

   - Extracts the task description from the `## Task N:` heading in tasks.md.
   - Uses the retry counter and test_fix_retries to show the number of retries for each phase in the Retries column.
   - Test gate row shows wall time for the test run (from TIMER logs or test gate duration).

   - Posts the table as a PR comment with `gh pr comment "$pr_number" --body "$table"`.

2. In `_handle_merged()`, start `_post_performance_summary` in the background (`&`) after the merge succeeds and before advancing to the next task. Start the next task immediately.
3. If the gh API call fails (network, rate limit), log a WARNING and discard — this is best-effort observability, not critical path.
4. Test the table format with all phases present and with no fixer phase after a clean review. Verify that the next task can start while the summary runs in the background and that a gh failure does not stop the pipeline.

## Task 71: Soft pause and task content validation

**Two parts:**

**Part 1: Soft pause.** Currently `PAUSE` stops everything on the next tick — even if a coder or fixer is mid-flight, the next tick won't process the result. Change PAUSE behavior:
- `touch .pr-pipeline/PAUSE` (empty file) — **soft pause**: the current phase runs to completion (coder finishes, test gate runs, fixer finishes, etc.). The dispatcher processes the current agent's result, changes state, then stops. No new phase or task starts.
- `echo "NOW" > .pr-pipeline/PAUSE` (file contains "NOW") — **hard pause**: the dispatcher exits immediately on the next tick, as it does now.
- To edit tasks.md safely, request a soft pause and watch the log until the current phase finishes. Edit tasks.md, then run `rm PAUSE`.

**Implementation:**
1. In `entry-common.sh` (or wherever PAUSE is checked): read the PAUSE file content. If it contains "NOW", exit immediately (current behavior). If it's empty, set a flag `_AUTOPILOT_SOFT_PAUSE=1` and continue into the tick.
2. At the end of each handler (`_handle_pending`, `_handle_reviewed`, `_handle_fixed`, etc.), check `_AUTOPILOT_SOFT_PAUSE` after the state transition. If the flag is set, log `"Soft pause — stopping after phase completion"` and exit before the next phase starts.
3. During a soft pause, continue to run `_handle_pr_open` and the crash recovery handlers `_handle_implementing`, `_handle_fixing`, and `_handle_merging`. These handlers check state without starting new work.

**Part 2: Task content validation.** Detect changes to tasks.md while a task is running.
1. When `_handle_pending` creates the task branch, compute a hash of the task body (`extract_task | md5`) and write it to state: `write_state "$project_dir" "task_content_hash" "$hash"`.
2. When starting the coder or fixer, hash the task body again using the current tasks.md on main. Compare the new hash with the stored hash. If they differ, log a WARNING: `"Task content changed since branch creation — task may have been renumbered"`. Continue running so the operator can decide whether to pause and reset.
3. Write tests covering: soft pause lets current phase finish, hard pause exits immediately, task hash matches on unchanged tasks, task hash mismatch logs warning.

## Task 72: Coder retry preserves previous work and gets failure context

**Problem:** When the coder crashes or times out, `_handle_pending()` deletes the task branch (line 52-60) and creates a fresh one from main. All progressive commits from the previous attempt are destroyed. The retry coder starts completely blind — no knowledge of what the previous coder accomplished or why it failed. This wastes 30+ minutes of work per retry.

**Contrast with fixer:** The fixer gets diagnosis hints via `consume_diagnosis_hints()` and resumes the coder's session via `_resolve_session_id()`. The coder retry gets nothing.

**Fix — three-phase retry strategy** (default `AUTOPILOT_MAX_RETRIES=5`):

**Phase A: Preserve and continue (retries 1–2).** Keep the existing branch and feed failure context to the retry coder so it can continue from where the previous attempt left off.
1. In `_handle_pending()`, when `retry_count` is 1 or 2 and `task_branch_exists` is true, do NOT delete the branch. Check out the existing branch so the coder can continue from its current state.
2. If the branch has unpushed commits, push them before spawning the retry coder so they're not lost.
3. In `_retry_or_diagnose()`: before setting status to pending, save failure context to a file: `logs/coder-retry-hints-task-N.md`. Include: the exit code, the last 20 lines of the coder's output (from the output JSON if available), and a git log of commits already on the branch.
4. In `build_coder_prompt()` (or `_handle_pending()`): when `retry_count` is 1 or 2, read the retry hints file and append it to the prompt: "Previous attempt context: [hints]. Continue from the existing commits on this branch."

**Phase B: Reset and start fresh (retries 3+).** The coder's approach may be wrong. Delete the branch and start over. Still tell the coder why previous attempts failed.
1. In `_handle_pending()`, when `retry_count >= 3` and `task_branch_exists` is true, delete the branch and create a new one from the target branch, as before.
2. Append a brief note to the coder prompt: "Previous attempts (N) failed — starting fresh. Avoid the approaches that led to: [one-line summary from hints file]."
3. Remove the hints file after a successful coder run, regardless of the retry count.

**Phase C: Diagnosis (retry count exceeds max).** As before, `_retry_or_diagnose()` runs the diagnosis agent and skips to the next task.

**Write tests covering:** retries 1–2 preserve branch commits and include hints in prompt, retries 3+ delete branch and start fresh, first attempt (retry 0) still deletes stale branches, hints file cleaned up after success, phase boundary at retry_count=3.

## Task 73: Derive stale lock threshold from coder timeout automatically

**Problem:** `AUTOPILOT_STALE_LOCK_MINUTES` and `AUTOPILOT_TIMEOUT_CODER` both default to 45 minutes. A coder finishing right at the timeout boundary races with stale lock detection — the lock cleaner can kill a lock that's still legitimately held. These are two independent configs that must stay in sync manually, which is fragile.

**Fix:**
1. Remove `AUTOPILOT_STALE_LOCK_MINUTES` as a user-facing config. Compute `stale_threshold = max(TIMEOUT_CODER, TIMEOUT_FIXER, TIMEOUT_SPEC_REVIEW) / 60 + 5` automatically. This adds a 5-minute buffer to the longest agent timeout in minutes.
2. In `is_lock_stale()` (state.sh:347), replace `local stale_minutes="${AUTOPILOT_STALE_LOCK_MINUTES:-45}"` with a call to a new helper, `_compute_stale_lock_minutes()`. The helper reads the timeout settings and adds the buffer.
3. Keep `AUTOPILOT_STALE_LOCK_MINUTES` as an optional override. Use the explicit value if set. Otherwise, derive the value from the agent timeouts. Log the effective value at startup in `_log_effective_config()`.
4. Update `docs/configuration.md` to document the new behavior: "Defaults to longest agent timeout + 5 minutes. Override with `AUTOPILOT_STALE_LOCK_MINUTES` if needed."
5. Write tests: default derivation produces correct value, explicit override takes precedence, changing coder timeout changes stale threshold.

## Task 74: `autopilot init` — interactive project setup command

**Problem:** Setting up a new project takes 6+ manual steps. New users must read the full getting-started document and copy example files by hand. Users should be able to run `cd my-project && autopilot init && autopilot start`.

**Implement `bin/autopilot-init`** — an interactive command that creates the project files and sets up scheduling with the pipeline paused.

**Behavior:**
1. **Verify prerequisites**: check for `claude`, `gh`, `jq`, `git`, and `timeout`. Print installation instructions for each missing tool. Most users will only need to install `coreutils`, which provides `timeout` on macOS. Abort if any required tool is missing.
2. **Verify git repo**: confirm that the current directory is a git repo with a GitHub remote. If no git repo exists, offer to run `git init`. If no GitHub remote exists, offer to create one with `gh repo create`. These options let users start in an empty directory.
3. **Verify `gh auth`**: run `gh auth status` and check it's authenticated. If not, prompt the user to run `gh auth login`.
4. **Scaffold `tasks.md`**: if no tasks file exists, generate a sample `tasks.md` with 2 simple starter tasks that work in any repo. Print: `"Generated tasks.md with sample tasks — edit with your own tasks or try it as-is."` Skip if `tasks.md` already exists. The sample tasks should be:
   - **Task 1: Add README.md** — "Create a README.md describing this project. Include: what it does, how to install, how to run, and how to test. Infer the project purpose from existing files."
   - **Task 2: Add .gitignore** — "Create a .gitignore appropriate for this project. Detect the language/framework from existing files and include the standard ignore patterns (build artifacts, dependency dirs, IDE files, OS files)."
   Also update `examples/tasks.example.md` to match — keep the existing 5-task template as-is but add a comment at the top noting that `autopilot init` generates a minimal starter version.
5. **Scaffold `autopilot.conf`**: skip this step if the config file already exists. Otherwise, generate one with `--dangerously-skip-permissions` enabled. Unattended mode requires this flag. Ask the user if they have a test command. If they do, set `AUTOPILOT_TEST_CMD` to that command.
6. **Update `.gitignore`**: append `.autopilot/` if not already present.
7. **Account detection**: check whether `~/.claude-account1/` and `~/.claude-account2/` exist. If both directories exist, suggest the two-account setup. If neither exists, explain that a single account is sufficient.
8. **Set up scheduling**: run `autopilot-schedule` to install launchd agents. On Linux, print cron instructions instead.
9. **Touch PAUSE file**: create `.autopilot/PAUSE` so the pipeline stays paused after installation.
10. **Print summary**: list what the command created or modified and tell the user `"Setup complete. Edit tasks.md if needed, then run: autopilot start"`.

**Idempotent**: when users run `autopilot init` again, skip existing files and add only what's missing.

**Install**: No Makefile change is needed. `make install` uses the `for f in bin/autopilot-*` wildcard to install all new binaries.

**Write tests**: In `tests/test_init.bats`, run `autopilot-init` in a temporary git repo with a mocked `gh`. Verify that the command creates all required files, updates `.gitignore`, and creates the PAUSE file. Run it again and verify that it neither duplicates `.gitignore` entries nor overwrites tasks.md.

## Task 75: `autopilot doctor` — pre-run setup validation command

**Problem:** Users cannot validate the project setup before running the pipeline. They discover configuration errors only when the pipeline runs, and the log messages are hard to understand.

**Implement `bin/autopilot-doctor`** — a non-interactive command that checks an existing setup, reports whether each check passes or fails, and explains how to fix each failure.

**Checks:**
1. All prerequisites installed and on PATH (`claude`, `gh`, `jq`, `git`, `timeout`).
2. `gh auth status` passes.
3. Verify that the tasks file exists and contains at least one `## Task` heading.
4. Verify that `autopilot.conf` exists. Source it and check for syntax errors.
5. `.autopilot/` is in `.gitignore`.
6. Verify that `gh repo view` succeeds to confirm that the GitHub remote is reachable.
7. If `AUTOPILOT_CLAUDE_FLAGS` includes `--dangerously-skip-permissions`, verify that the Claude Code settings allow the flag.
8. If two account directories are configured, verify that both exist and are accessible.
9. **Claude smoke test**: run `claude -p "respond with OK" --max-turns 1 --output-format json` and verify that the command succeeds. This tests the binary, authentication, and API access. If both `~/.claude-account1/` and `~/.claude-account2/` exist, test each account with its own `CLAUDE_CONFIG_DIR`. Report each account's status:
   ```
   [PASS] Claude account 1 — API responding (claude-account1)
   [PASS] Claude account 2 — API responding (claude-account2)
   ```
   or:
   ```
   [PASS] Claude — API responding (default config)
   [WARN] Only one Claude account detected — pipeline will work but coder and reviewer share rate limits
   ```

**Output format:** Show whether each check passed or failed. For each failure, print a one-line instruction explaining how to fix it. Example:
```
[PASS] claude CLI found at /Users/you/.local/bin/claude
[PASS] gh authenticated as youruser
[FAIL] No tasks file found — run: autopilot init
[PASS] autopilot.conf is valid
```

Exit 0 if all checks pass. Exit 1 if any check fails.

**Install**: No Makefile change is needed. `make install` uses the `for f in bin/autopilot-*` wildcard to install all new binaries.

**Write tests**: In `tests/test_doctor.bats`, verify that all checks pass when the project is fully configured. Verify that each failure produces the expected error message and fix instruction.

## Task 76: `autopilot start` — validate and start the pipeline

**Problem:** `autopilot init` leaves the pipeline paused. Users need one command to validate the setup and start the pipeline.

**Implement `bin/autopilot-start`:**
1. Run `autopilot-doctor`. If any check fails, print the failures and abort before starting the pipeline.
2. If all checks pass, remove the `.autopilot/PAUSE` file.
3. Print: `"Pipeline started. Watch progress: tail -f .autopilot/logs/pipeline.log"`.
4. If the PAUSE file doesn't exist (pipeline already running), print: `"Pipeline is already running."` and exit 0.

**Steps for new users:**
```bash
cd my-project
autopilot init     # scaffolds files, sets up scheduling, paused
# optionally edit tasks.md
autopilot start    # validates setup, removes PAUSE, pipeline begins
```

**Install**: No Makefile change is needed. `make install` uses the `for f in bin/autopilot-*` wildcard to install all new binaries.

**Write tests**: In `tests/test_start.bats`, verify that start removes PAUSE after doctor passes and aborts if doctor fails. Verify that running start again leaves an already running pipeline unchanged.

## Task 77: Postfix tests should use the two-phase parallel bats runner

`_run_postfix_tests()` in `lib/postfix.sh` runs `_run_test_cmd()` directly, which executes bats sequentially. The test gate in `lib/testgate.sh` already detects bats and routes to `_run_test_gate_bats()` which uses the two-phase parallel runner (`lib/twophase.sh` with `--jobs 10`). The postfix runner should do the same — when the test command is bats, use the two-phase parallel runner instead of sequential execution. This matters because autopilot's test suite (822+ tests) takes over 5 minutes sequentially but well under 300s in parallel, causing postfix tests to hit the timeout and trigger unnecessary fixer retries.

## Task 78: Warn on ambiguous task file detection

**Problem:** `detect_tasks_file()` uses glob fallback (`*implementation*guide*.md`) that can match multiple files. It silently picks the first match with no warning. If a user has both `tasks.md` and an implementation guide, or multiple implementation guides, they won't know which file the pipeline is using.

**Fix:**
1. In `detect_tasks_file()`, count all matches after the fallback glob finds a file. If more than one file matches, log a WARNING: `"Multiple task files found: [list]. Using: [chosen]. Set AUTOPILOT_TASKS_FILE to be explicit."`.
2. In `autopilot doctor` (Task 74): add a check that counts task file candidates. If ambiguous, print a `[WARN]` with the list and suggest setting `AUTOPILOT_TASKS_FILE`.
3. Write tests: single match produces no warning, multiple matches log warning with file list, explicit `AUTOPILOT_TASKS_FILE` suppresses the warning.

## Task 79: Scaffold a default CLAUDE.md for autopilot projects

**Problem:** Users who haven't used Claude Code much don't know what to put in CLAUDE.md. Without good project instructions, the coder agent makes poor decisions — over-engineers, skips tests, creates messy commits. A good default CLAUDE.md dramatically improves agent behavior for unattended runs.

**What to build:**

1. **Create `examples/CLAUDE.example.md`** — Write a template of 40-50 lines that covers the following engineering standards for unattended agents:
   - **Unattended mode**: "You are running as an unattended agent. Do not ask questions — make reasonable decisions and continue. Do not hang waiting for input."
   - **Commit discipline**: use conventional commit prefixes (`feat:`, `fix:`, `test:`, etc.). Never commit secrets or .env files. Keep commits small and focused.
   - **Testing**: write tests alongside the implementation. Run the tests before marking the work complete. Fix failing tests without skipping them.
   - **Don't over-engineer**: implement only what the task asks. Don't add features, refactor unrelated code, or add unnecessary abstractions.
   - **File hygiene**: keep functions under 50 lines and files under 400 lines. Prefer editing existing files over creating new ones.
   - **Project config placeholder section** (user fills in):
     ```
     # Project Details
     # Language: [e.g., Python, TypeScript, Go]
     # Framework: [e.g., Flask, Next.js, none]
     # Test command: [e.g., pytest, npm test, make test]
     # Lint command: [e.g., ruff check, eslint, none]
     ```
   - Use the user's global CLAUDE.md as a reference. Include only the rules that matter most for unattended operation.

2. **Add to `autopilot init`** (Task 73): after creating tasks.md and autopilot.conf, check for CLAUDE.md:
   - If the project's `CLAUDE.md` exists and has more than 10 lines, skip generation and print `"Existing CLAUDE.md found — skipping."`
   - Otherwise, if the global `~/.claude/CLAUDE.md` exists and has more than 10 lines, skip generation and print `"Global CLAUDE.md found with engineering standards — skipping project CLAUDE.md."`
   - Otherwise, copy `examples/CLAUDE.example.md` to the project root as `CLAUDE.md`. Print `"Generated CLAUDE.md with default agent instructions — edit the Project Details section for your stack."`

3. **Write tests**: `tests/test_init.bats` additions — verify CLAUDE.md is created when none exists, verify it's skipped when project CLAUDE.md has >10 lines, verify it's skipped when global CLAUDE.md has >10 lines, verify the template has the placeholder section.

## Task 80: Update documentation for Tasks 68–79

**Goal:** Update all documentation to describe current behavior after Tasks 68–79. Write a reference for users and omit the change history.

**Files to update:**

1. **`docs/autopilot-plan.md`** — Make targeted updates for any new capabilities, config variables, or architectural changes from Tasks 68–79. Preserve existing structure and prose; only fix sections that are inaccurate. If any planned features were never implemented, list them in a PR comment (not in the doc itself) so they can be tracked.
2. **`docs/getting-started.md`** — Document the current setup steps. Include `autopilot init`, `autopilot doctor`, and `autopilot start` if they exist. Verify that the "First Project Walkthrough" matches the steps a new user would follow.
3. **`docs/configuration.md`** — Check `lib/config.sh` for new `AUTOPILOT_*` variables. Give the default value, a description, and an example for each.
4. **`docs/task-format.md`** — Document how autopilot detects task files and how it handles ambiguous matches, if applicable.
5. **`docs/architecture.md`** — Document the current coder retry strategy, stale lock handling, init/doctor/start commands, and CLAUDE.md scaffolding as they exist in the code.
6. **`README.md`** — Update the quick-start guide and feature list to match current capabilities.

**Process:** Compare each documentation file with the corresponding source code. Describe current behavior for a new user. Omit the change history.

---

## Task 81: Refactor branch operations to use worktrees

**Problem:** autopilot checks out task branches directly in the project's working tree. The user can't work in the repo while autopilot runs, and two agents can't use the repo at the same time. A coder crash can leave uncommitted changes in the working tree.

**Solution:** Each task gets its own git worktree at `.autopilot/worktrees/task-N/`. The user's working tree is never touched.

**Refactor branch operations in `lib/git-ops.sh`:**
1. In `create_task_branch()`, replace `git checkout -b` with `git worktree add .autopilot/worktrees/task-N -b pr-pipeline/task-N`. Return the worktree path.
2. `delete_task_branch()`: use `git worktree remove --force .autopilot/worktrees/task-N` then `git branch -D`. Must use `--force` because coder crashes leave dirty worktrees (uncommitted changes), and `git worktree remove` without `--force` fails on dirty worktrees.
3. In `task_branch_exists()`, check the worktree list and whether the branch exists.
4. Add a `get_task_worktree_path()` helper that returns `.autopilot/worktrees/task-N`.

**Config fallback:**
1. Add the `AUTOPILOT_USE_WORKTREES` config variable. It defaults to `true`.
2. When set to `false`, use the current direct-checkout behavior. This supports projects with relative symlinks that escape the repo or other worktree-incompatible setups.
3. Document the fallback in `docs/configuration.md`.

**Write tests:** worktree is created in correct location, branch exists after creation, delete removes both worktree and branch, `get_task_worktree_path` returns correct path, fallback to direct checkout when `AUTOPILOT_USE_WORKTREES=false`.

## Task 82: Update coder/fixer to run inside worktree path

**Depends on:** Task 81.

**Problem:** After Task 81 creates worktrees, the coder and fixer still need to be told to run inside the worktree instead of the project root.

**Changes:**
1. In `_handle_pending()`: after `create_task_branch`, get the worktree path via `get_task_worktree_path()` and pass it (not `$project_dir`) to `run_coder`.
2. In `run_coder()` (`lib/coder.sh`), accept a `work_dir` parameter. Use `cd` to enter the worktree before invoking Claude so the coder uses the worktree's files.
3. In `run_fixer()` (`lib/fixer.sh`), accept `work_dir` and use `cd` to enter the same worktree the coder used.
4. **CLAUDE.md and .claude/ handling:** Worktrees share git config and refs but NOT untracked/gitignored files. If CLAUDE.md is tracked, it will exist in the worktree checkout. But if CLAUDE.md or `.claude/` is untracked or gitignored (common), it won't exist in the worktree. After creating the worktree, symlink untracked CLAUDE.md and `.claude/` from the main working tree into the worktree if they exist and aren't already present. Also verify Claude Code resolves `.claude/settings.json` (project-level settings) correctly from the worktree path.
5. Commit and push from the worktree. Git treats the worktree as a full checkout.
6. When `AUTOPILOT_USE_WORKTREES=false`, pass `$project_dir` as `work_dir` (current behavior).

**Write tests:** Verify that the coder runs and commits in the worktree and that the fixer reuses it. Verify that Git can push from the worktree and that CLAUDE.md is accessible there.

## Task 83: Include PR comments in merger and fixer context

**Problem:** The merger agent only receives the PR diff and its prompt. It cannot read PR comments — so when the fixer posts an explanation for why certain feedback doesn't require a code change (e.g., "the Makefile wildcard already covers this"), the merger never sees it and keeps rejecting for the same reason. Similarly, human-posted comments (like "please also fix X") don't reach the fixer. This creates infinite reject loops and makes human intervention invisible to the agents.

**Implementation:**

1. **Fetch PR comments before merger review.** In `lib/merger.sh`, fetch all PR comments with `gh pr view --comments` or `gh api` before starting the merger agent. Use the reviewer SHA marker timestamps to include only comments posted after the last review round.

2. **Append comments to the merger prompt.** Add a "PR Discussion" section with the relevant PR comments, including fixer explanations and clarifications from people.

3. **Also include comments in the fixer prompt.** The fixer already gets review feedback, but human-posted comments (like "please also fix X") should also be included. Update `lib/fixer.sh` to fetch and append PR comments to the fixer's context.

4. **Truncate if too large.** If comments exceed 2000 lines, include only the most recent ones. Log a warning that older comments were truncated.

**Write tests:** `tests/test_merger_comments.bats` — verify that PR comments are fetched and included in the merger prompt. Verify filtering by timestamp works. Verify the fixer also receives comments.

---

## Task 84: Worktree cleanup in `_handle_merged()` and on retry/diagnosis

**Depends on:** Task 81.

**Problem:** Worktrees accumulate if not cleaned up after merge, retry skip, or crash.

**Changes:**
1. In `_handle_merged()`: ensure all data extraction from the worktree (metrics, test output, coverage reports) completes BEFORE removal. Then run `git worktree remove --force .autopilot/worktrees/task-N`. Strict ordering: record metrics → extract data → remove worktree.
2. When `_retry_or_diagnose()` skips a task because it exceeded the retry limit, remove the worktree before advancing to the next task.
3. Add `cleanup_stale_worktrees()` helper: list all worktrees under `.autopilot/worktrees/`, check both branch existence AND pipeline state. Only remove a worktree if its task number is less than the current task in state.json AND the branch has been deleted or merged. This prevents racing with concurrent operations (e.g., reviewer reading the worktree while merger deletes the branch).
4. Handle two cases. After a manual deletion, the worktree directory may exist even though `git worktree list` omits it. The branch may also remain after the worktree has been removed.
5. When `AUTOPILOT_USE_WORKTREES=false`, skip all worktree cleanup.

**Write tests:** worktree removed after merge, worktree removed on task skip, stale worktree detected and cleaned, missing worktree directory handled gracefully.

## Task 85: Worktree symlink scanner

**Known limitation:** Git worktrees break relative symlinks that point outside the repo (e.g., `data -> ../../shared-data`) because the worktree lives at `.autopilot/worktrees/task-N/` — a different depth than the project root.

1. Add `check_worktree_compatibility()` to `lib/preflight.sh`. Find tracked symlinks with `git ls-files -s | grep ^120000`. If any resolve to paths outside the repo root, log a WARNING that lists them.
2. Add this check to `autopilot doctor` (Task 74). If the scan finds symlinks that point outside the repo, print `[WARN] Symlinks that escape repo found: [list]. Worktrees may break these. Set AUTOPILOT_USE_WORKTREES=false if needed.`
3. In `autopilot init`: if symlinks are detected, automatically set `AUTOPILOT_USE_WORKTREES=false` in the generated `autopilot.conf` and print a message explaining why.
4. **Runtime check:** Run the symlink scan in `create_task_branch()` (Task 81) before creating the worktree. Developers can add symlinks after init. For example, if a developer adds `data -> ../../shared-data` in commit 50, task 51 would fail without warning unless the scan runs again.
5. Document this known limitation in the worktrees section of `docs/configuration.md`.

**Write tests:** Verify that the scanner detects symlinks that point outside the repo and ignores internal symlinks. When the scanner finds a symlink that points outside the repo, verify that init automatically disables worktrees and doctor prints a warning.

## Task 86: Worktree dependency installation

**Depends on:** Task 81.

**Problem:** New worktrees lack `node_modules/`, Python virtual environments, and other dependency directories. The coder's tests will fail unless the dependencies are installed.

**Changes:**
1. After creating a worktree in `create_task_branch()`, detect the project type and install dependencies:
   - If `package.json` exists → run `npm install` (or `yarn install` / `pnpm install` based on lockfile)
   - If `requirements.txt` or `pyproject.toml` exists → **create a venv first** (`python -m venv .venv`), then activate and `pip install`. Do NOT run bare `pip install` — that installs to system Python, which is wrong and potentially destructive.
   - If `Gemfile` exists, run `bundle install`.
   - If `go.mod` exists, run `go mod download`.
2. Add `AUTOPILOT_WORKTREE_SETUP_CMD` config for custom setup commands (runs after auto-detection).
3. **Dependency install failure is a hard error by default.** If `npm install` or `pip install` fails, the worktree has no dependencies and the coder will burn tokens on tests that immediately crash on missing imports. Log the error and abort the task (transition to retry). Add `AUTOPILOT_WORKTREE_SETUP_OPTIONAL=true` config to opt into soft-fail behavior for projects where dependency install isn't needed.
4. When `AUTOPILOT_USE_WORKTREES=false`, skip dependency installation.

**Write tests:** dependency install runs for detected project types, Python creates venv before pip install, custom setup command works, setup failure aborts task by default, `AUTOPILOT_WORKTREE_SETUP_OPTIONAL=true` allows soft-fail, no install when worktrees disabled.

## Task 87: Update tests to verify worktree isolation

**Depends on:** Tasks 81-82, 84.

**Problem:** Existing integration tests (Tasks 34-37) assume direct checkout. They need updating to verify the worktree-based flow.

**Changes:**
1. Update `tests/test_dispatcher.bats`. After a dispatcher tick in the `pending` state, verify that a worktree exists at `.autopilot/worktrees/task-N/` and that the mock coder ran inside it.
2. Update the full cycle test in `tests/test_dispatcher.bats` to verify that the pipeline removes the worktree after the merge.
3. Add worktree-specific tests:
   - User's working tree is untouched during the entire pipeline cycle (no checkout, no dirty files).
   - Verify that the worktree remains available throughout review so the reviewer can read it while the PR is open.
   - Kill the coder mid-run. Verify that the next tick removes the worktree despite uncommitted changes. Removal requires `--force`.
4. Add a test with `AUTOPILOT_USE_WORKTREES=false` to verify that the entire pipeline still runs with direct checkout.

**Write tests:** Cover all cases above. Do not change production code.

## Task 88: Add OpenAI Codex as a reviewer backend

**Problem:** Currently all reviews come from Claude. A single model has blind spots — adding a second model (Codex) as a reviewer provides diversity of perspective and catches issues Claude might miss.

**Implementation:**

1. **Add `codex` reviewer type in `lib/reviewer.sh`:**
   - Detect if `codex` CLI is installed (`which codex`). If not, skip with a log message — Codex is optional, not required.
   - Use `codex exec` in headless mode with `--output-schema` to get structured JSON findings.
   - Include the same PR diff that Claude reviewers receive. Ask Codex to check for correctness, bugs, and design issues.
   - Parse the JSON response: extract `findings[]` with `title`, `body`, `code_location.absolute_file_path`, `code_location.line_range`, and `confidence_score`.

2. **Post findings as PR comments:**
   - Map Codex findings to GitHub PR review comments using `gh api`. Post inline comments at the file/line specified by each finding.
   - Filter by confidence score — only post findings above `AUTOPILOT_CODEX_MIN_CONFIDENCE` (default: 0.7) to reduce noise.
   - Prefix comments with `🔍 Codex Review` to distinguish them from Claude reviews.

3. **Configuration:**
   - `AUTOPILOT_REVIEWERS="design:general:codex"` — Add `codex` to the colon-separated reviewer list. The default list excludes Codex because it requires an OpenAI API key.
   - `AUTOPILOT_CODEX_MODEL` — model to use (default: latest codex model — verify at implementation time, likely `gpt-5.4-codex` or newer).
   - `AUTOPILOT_CODEX_MIN_CONFIDENCE` — minimum confidence threshold for posting findings (default: `0.7`).
   - Codex uses its own API key from the `OPENAI_API_KEY` environment variable. OpenAI bills separately from Anthropic.

4. **Create `codex-output-schema.json`** in `examples/` to define the expected output format for `codex exec --output-schema`.

5. **Update `autopilot doctor`:** If the reviewer list includes `codex`, verify that the CLI is installed and `OPENAI_API_KEY` is set. If either is missing, print `[FAIL]` with installation instructions.

6. **Update `docs/configuration.md`:** Document how to set up Codex as a reviewer, which API key it requires, and how to adjust the confidence threshold.

**Write tests:** mock `codex` binary (same pattern as mock `claude`), verify findings are parsed and posted as PR comments, verify confidence filtering works, verify Codex is skipped gracefully when not installed, verify `autopilot doctor` checks for Codex when configured.

---

## Task 89: Final documentation pass — complete reference for all features

**Goal:** Comprehensive final audit of all documentation against the full codebase. Every doc file must accurately describe the project as it exists — written as user-facing reference material, not a changelog.

**Files to update:**

1. **`docs/autopilot-plan.md`** — Final pass. Audit each section against the actual codebase and make targeted fixes where the doc has drifted. Preserve existing structure and prose. If any planned features remain unimplemented, list them in a PR comment (not in the doc itself) so they can be tracked.
2. **`docs/getting-started.md`** — Verify that every section matches current behavior. Document worktree isolation (`.autopilot/worktrees/task-N/`, `AUTOPILOT_USE_WORKTREES`). Check the multi-account setup instructions and every troubleshooting entry for accuracy.
3. **`docs/configuration.md`** — Run `grep -r 'AUTOPILOT_' lib/config.sh` to list all variables. Verify that each entry gives the correct default, description, and example. Add missing variables and remove obsolete ones.
4. **`docs/task-format.md`** — Verify that the document describes how autopilot detects and parses task files and which heading formats it accepts.
5. **`docs/architecture.md`** — Verify that the state machine diagram includes every state. Document the worktree lifecycle and all agents (coder, fixer, test-fixer, reviewer, merger). Add a module map with a one-line description of each `lib/*.sh` file.
6. **`README.md`** — Final pass: feature list, install instructions, quick-start, and links to docs. Ensure it's accurate and complete for a new user.

**Process:** Compare the header comment in every `lib/*.sh` file with the documentation and add any missing information. Describe current behavior for new users. Omit changelogs and bug fix history.

---

## Task 90: Round cost values to cents in metrics output

The metrics comment posted on PRs displays raw floating-point cost values (e.g. `$1.2961435000000001`). Round all cost values to two decimal places (cents) before display. Find where cost values are formatted for the PR comment and apply rounding there. The total row already rounds correctly — apply the same rounding to per-phase rows (Coder, Fixer, Merger, etc.). Write a test verifying that cost values in the metrics comment are formatted to exactly two decimal places.

---

## Task 91: Save reviewer agent output JSON for metrics tracking

Reviewer agents run but their output JSON files are never saved to the logs directory. The metrics summary (`_aggregate_reviewer_data()` in `lib/perf-summary.sh`) expects files matching `reviewer-*-task-N.json` in the logs directory, but none exist. This means the "Review" row is missing from every metrics table on PRs. Find where reviewer agents are spawned and ensure their output is saved as `reviewer-{persona}-task-{N}.json` in the logs directory, matching the pattern that `_aggregate_reviewer_data()` reads. Write a test verifying reviewer JSON files are created after a review run.

---

## Task 92: Fix spec review — runs but produces no output and creates no issues

The periodic spec compliance review (`lib/spec-review.sh`) triggers every 5 tasks but silently fails. Evidence: on BuildBanner, spec reviews at tasks 10, 15, 20, 25, 30, 35 all completed in ~16 seconds with `exit=0`, but no `spec-review-after-task-*.md` output files were saved and no GitHub issues were created. 16 seconds is too fast for a real Claude review — `run_claude` is likely failing and the error is being swallowed. Debug `run_spec_review()` to find where it exits early without logging. Check that `run_claude` receives valid arguments, that `extract_claude_text` parses the output correctly, and that `_save_review_output` writes to the correct path. Add error logging at every early-return path so silent failures become visible. Write a test that verifies a spec review produces a non-empty output file.

---

## Task 93: Reviewers post comment even when no issues found

Currently, reviewer personas only post a PR comment when they find issues. If a review passes clean, no comment is posted. This makes it impossible to audit whether all reviewers actually ran by looking at the PR alone — you have to check pipeline.log. Change the reviewer to always post a comment for each persona, even when clean. For example: `### 🔍 Security Review\n\nNo issues found.` This makes the PR itself a complete audit trail. Write a test verifying that a clean review still produces a comment. See GitHub issue #80.

---

## Task 94: Create sacrificial test repo scaffold for live tests

**Problem:** Autopilot has unit tests (bats with mocks) and `autopilot doctor` (dependency checks), but no way to verify the full pipeline end-to-end with real Claude invocations, real git operations, and real GitHub PRs. We need a minimal sacrificial project that autopilot can run against to validate the entire flow.

**Implementation:**

1. **Create `lib/live-test.sh`** with a `scaffold_test_repo()` function that initializes a minimal Python project:
   - `src/mathlib.py` — a small math utility module with 3-4 simple functions (e.g., `add`, `subtract` — intentionally incomplete so tasks have something to implement).
   - `tests/test_mathlib.py` — pytest tests for existing functions.
   - `requirements.txt` — just `pytest`.
   - `.gitignore` — standard Python ignores.
   - `CLAUDE.md` — minimal project instructions (pure Python, pytest, keep it simple).
   - `README.md` — one-paragraph description.

2. **Create `examples/live-test-tasks.md`** with 6 tasks designed to exercise the full pipeline:
   - **Task 1:** Add a `multiply(a, b)` function with tests. (Simple happy path — exercises coder + test gate + reviewers + merger.)
   - **Task 2:** Add a `divide(a, b)` function with tests. The function must raise `ValueError` on division by zero. This task exercises review feedback on input validation.
   - **Task 3:** Add a `factorial(n)` function with tests. Verify that `factorial(0) == 1` and that negative input raises `ValueError`. This task tests slightly more complex logic.
   - **Task 4:** Write tests for the untested `subtract(a, b)` function. The scaffold includes `subtract` in `mathlib.py` but has no tests for it. Add comprehensive tests including edge cases (negative numbers, zero, floats). (Exercises test-only task — different shape from the others.)
   - **Task 5:** Extract input validation into a `validate_number()` helper that `divide` and `factorial` both call. Add tests for the helper. This task exercises review of a refactoring change.
   - **Task 6:** Add a `power(base, exp)` function with comprehensive tests. The function must return a float for negative exponents. This final task exercises the full pipeline again.

   Tasks must be simple enough for Haiku to implement correctly in one pass. Each task body should be 3-5 sentences max.

3. **Create `examples/live-test-autopilot.conf`** with defaults for live tests:
   - `AUTOPILOT_CLAUDE_MODEL=claude-haiku-4-5-20251001`
   - `AUTOPILOT_TIMEOUT_CODER=300` (5 min for these simple tasks)
   - `AUTOPILOT_TIMEOUT_FIXER=180` (3 min)
   - `AUTOPILOT_TIMEOUT_REVIEWER=180` (3 min)
   - `AUTOPILOT_TIMEOUT_MERGER=180` (3 min)
   - `AUTOPILOT_REVIEWERS=general,dry,performance,security,design` (run all 5 reviewers)
   - `AUTOPILOT_TEST_CMD=pytest` (explicit, no auto-detection needed)
   - `AUTOPILOT_BRANCH_PREFIX=autopilot` (overridden at runtime to `live-YYYYMMDD-HHMMSS` in `--github` mode)
   - `AUTOPILOT_TARGET_BRANCH=main`
   GitHub org for `--github` mode is hardcoded to `diziet` in `lib/live-test.sh` (not a config var — the config parser only accepts `AUTOPILOT_*` known vars).

**Write tests:** In `tests/test_live_test_scaffold.bats`, verify that `scaffold_test_repo()` creates all expected files, pytest passes on the scaffold, and tasks.md contains the expected number of tasks.

---

## Task 95: Create `bin/autopilot-live-test` entry point and orchestration

**Depends on:** Task 94.

**Problem:** A full live test needs one command to scaffold the repo, configure autopilot, run the dispatcher loop, and collect results.

**Implementation:**

1. **Create `bin/autopilot-live-test`** as the entry point for these subcommands:
   - `autopilot-live-test run [--github] [--keep]` — run a full live test.
   - `autopilot-live-test status` — check the status of a running or completed live test.
   - `autopilot-live-test clean` — remove live test artifacts.

2. **`run` subcommand logic** (in `lib/live-test.sh`):
   - Create the test directory at `.autopilot/live-test/run-YYYYMMDD-HHMMSS/`.
   - Call `scaffold_test_repo()` to initialize the project in the test directory.
   - Run `git init` in the test repo and create the initial commit.
   - If the user specifies `--github`, create `diziet/autopilot-live-test` on GitHub if the repo does not exist and push the scaffold. If the repo already exists, use a unique branch prefix (`live-YYYYMMDD-HHMMSS`) to avoid conflicts with previous runs. Set `AUTOPILOT_BRANCH_PREFIX=live-YYYYMMDD-HHMMSS` and `AUTOPILOT_TARGET_BRANCH=main` in the test config to isolate the test from any real pipeline.
   - Copy `examples/live-test-autopilot.conf` as the project's `autopilot.conf`.
   - Override `AUTOPILOT_TASKS_FILE` to point to the embedded tasks.
   - **Run in background:** Fork the live test loop into a background process and save its PID to `.autopilot/live-test/current/pid`. Redirect stdout and stderr to `.autopilot/live-test/current/output.log`. When the process exits after success, failure, or timeout, write the exit code to `.autopilot/live-test/current/exit_code`.
   - **The loop runs the real autopilot entry points** — not internal functions. It invokes `bin/autopilot-dispatch` and `bin/autopilot-review` against the scaffolded test repo directory on the same 15-second cadence as production. This exercises the full bootstrap, locking, quick guards, config loading, and state machine — exactly as a real project would. The only differences are the Haiku model override and shorter timeouts in `autopilot.conf`.
   - The loop monitors `metrics.csv` to detect when all tasks have reached `merged` status, or exits on the global timeout.
   - Print: "Live test started (PID XXXX). Run `autopilot live-test status` to check progress."

3. **`status` subcommand:** Read `.autopilot/live-test/current/` — show current task number, state, elapsed time, tasks completed/failed, estimated cost so far (from token_usage.csv if available). If the background process has exited, read `.autopilot/live-test/current/exit_code` and display the final result.

4. **`clean` subcommand:** Remove the `.autopilot/live-test/` directory. If the run used `--github`, do NOT delete the remote repo. Leave it available for inspection.

5. **`--keep` flag:** By default, remove the local test directory, including the scaffolded repo, worktrees, and locks, after the run succeeds or fails. Before cleanup, always copy the report (`report.md`), summary (`summary.txt`), exit code, and `output.log` to `.autopilot/live-test/latest/` so `autopilot live-test status` can display the results after cleanup. `--keep` preserves the entire test directory for debugging.

6. **Global timeout:** 60 minutes max for the entire run (aim to complete in 30). If exceeded, log the failure and exit. This prevents runaway costs.

7. **Config isolation:** The live test runs autopilot in a separate project directory, the scaffolded test repo. Autopilot already stores each project's `.autopilot/` state, locks, and logs in that project's directory. The live test needs no additional code to isolate its state from real pipelines.

**Write tests:** In `tests/test_live_test_run.bats`, verify that the entry point parses arguments correctly, `run` creates the expected directory structure, `status` reads the state correctly, and `clean` removes artifacts. Verify that the live test enforces the global timeout and saves the background process PID.

---

## Task 96: Live test result validation and reporting

**Depends on:** Task 95.

**Problem:** When the live test loop completes, verify that the pipeline succeeded and report whether the test passed or failed.

**Implementation:**

1. **Add `validate_live_test()` to `lib/live-test.sh`:**
   - Check `metrics.csv`: should have rows for every task (derive expected count from the tasks file, don't hardcode 6), all with `status=merged`. This is the source of truth — `state.json` only tracks the current task, not historical ones.
   - Verify that `phase_timing.csv` contains timing data for every task.
   - Verify that `token_usage.csv` contains entries for coder, reviewer, fixer, and merger agents.
   - If the run used `--github`, run `gh pr list --state merged` to verify that the pipeline created and merged the PRs.
   - Calculate total cost from `token_usage.csv` (sum the `cost_usd` column).
   - Calculate total wall time.

2. **Generate the report** at `.autopilot/live-test/current/report.md`:
   ```
   # Autopilot Live Test Report

   **Date:** 2026-03-07T14:30:00Z
   **Duration:** 23m 45s
   **Total cost:** $0.08
   **Result:** PASS (6/6 tasks completed)

   | Task | State | Duration | Cost | PR |
   |------|-------|----------|------|----|
   | 1 | completed | 3m 12s | $0.01 | #1 |
   | 2 | completed | 4m 05s | $0.02 | #2 |
   | ... | | | | |

   ## Failures
   None.
   ```

3. **Exit codes:**
   - `0` — all tasks completed successfully.
   - `1` — one or more tasks failed. The report identifies the failed tasks.
   - `2` — live test timed out.
   - `3` — live test setup failed (scaffold, git init, GitHub push).

4. **Write the summary to `.autopilot/live-test/current/summary.txt`** when the background process completes. The `status` subcommand prints the summary when it finds this file.

5. **Track the last result:** Point the `.autopilot/live-test/latest` symlink to the latest report so `autopilot live-test status` can always find it.

**Write tests:** `tests/test_live_test_report.bats` — verify `validate_live_test()` correctly identifies pass/fail scenarios (all complete, partial failure, timeout), report is generated with correct format, cost calculation is accurate, exit codes match expectations.

---

## Task 97: Live test integration with `autopilot doctor` and documentation

**Depends on:** Task 96.

**Problem:** Users need to know when and how to run a live test. Document the feature and show the last live test result in `autopilot doctor`.

**Implementation:**

1. **Update `bin/autopilot-doctor`:** Add a "Live Test" section at the end of the doctor output. Show:
   - Date, result (PASS/FAIL), duration, and cost of the last run.
   - Show "Never run" if no live test has run.
   - This is informational only — not a pass/fail check (live tests are optional).

2. **Update `docs/getting-started.md`:** Add a "Verifying Your Setup" section that mentions `autopilot live-test run` as the ultimate validation after `autopilot doctor` passes. Explain it runs 6 trivial tasks with Haiku (~$0.05 cost, ~30 min target runtime, 60 min max).

3. **Update `docs/configuration.md`:** Document the config overrides for live tests and the `examples/live-test-autopilot.conf` file.

4. **Add the `live-test` target to Makefile:** Make `make live-test` an alias for `bin/autopilot-live-test run`. By default, the test runs only locally. Use `make live-test-github` to run with `--github`.

5. **Update `README.md`:** Add `autopilot live-test` to the command reference table.

6. **Update `autopilot-status`:** Show "Live test: PASS (2026-03-07, $0.08)" or "Live test: never run" in the status output.

**Write tests:** In `tests/test_live_test_doctor.bats`, verify that the doctor output includes the live test section and shows the expected status both before the first run and after a completed run.

## Task 98: Include all failing test output in fixer prompt

**Problem:** When the test gate fails, the fixer only receives review feedback — it is not told which tests are failing or why. If the coder or fixer inadvertently breaks tests in unrelated modules (e.g., a change to `lib/state.sh` breaks `test_fixer.bats`), the fixer ignores those failures because they're "not my problem." The pipeline then stalls, exhausts retries, and the PR gets closed — even though the fixer could have fixed the issue if it knew about it.

Tests that already fail on main before the task starts also cause the test gate to fail. The fixer receives no explanation for those failures either.

**Implementation:**

1. **Capture full test output in the test gate.** When `run_test_gate()` in `lib/testgate.sh` runs the test suite, save both stdout and stderr in full to `.autopilot/logs/test-output-task-N.txt`. Continue to record the pass/fail result.

2. **Include failing test output in the fixer prompt.** If the test gate failed, append the failing test output to the prompt when `lib/fixer.sh` starts the fixer. Include every failing test, even if it is unrelated to the PR diff. Use this wording: "The following tests are failing. Some may be caused by your changes, others may be pre-existing. Fix all of them."

3. **Include failing test output in the test-fixer prompt.** When `lib/dispatch-handlers.sh` starts the test fixer in the `test_fixing` state, append the failing test output to its prompt too.

4. **Limit the test output in the prompt.** If the test output exceeds `AUTOPILOT_MAX_TEST_OUTPUT` (default: 500 lines), include only the last N lines. Test failures typically appear at the end. Log a warning when the output is truncated.

**Write tests:** In `tests/test_fixer_test_output.bats`, verify that both the fixer and test-fixer prompts include the test output when the test gate fails. Verify that the prompts include only the last N lines when the output exceeds the limit.

---

## Task 99: Log test suite results (count, duration, pass/fail) in PR comments

When postfix or test gate tests run, the pipeline only logs pass/fail to `pipeline.log`. There is no visibility on the PR itself into how many tests ran, how long they took, or whether a failure was a timeout vs actual test failure. After any test run (test gate, postfix, or fixer), add a summary to the relevant PR comment that includes: total test count, number passed, number failed, wall-clock duration, and whether the run was killed by timeout (exit code 124/137 from `timeout` command). Parse the test output generically — detect bats TAP output (`ok`/`not ok` lines), pytest output, or other common frameworks. Example format: `Tests: 1851 total, 1851 passed, 0 failed (312s)` or `Tests: 822/1851 ran, killed by timeout after 300s`. This makes test issues diagnosable from the PR without checking pipeline.log. Write a test verifying the summary is included in the PR comment for both pass and timeout scenarios.

---

## Task 100: Optimize test suite performance

**Problem:** The test suite (2000 tests) takes ~4 minutes with `bats --jobs 10`. Around 50 tests take 4-10 seconds each due to redundant per-test setup — primarily `git init`, creating commits, and building branch structures. The coder agent runs the full suite multiple times per task, so 4 minutes × 2-3 runs = 8-12 minutes burned on tests alone per task.

**Implementation:**

1. **Profile the test suite.** Run `bats --jobs 10 --timing tests/` and identify all tests that take >3 seconds. Group them by test file and root cause (Git repo setup, subprocess creation, or file I/O).

2. **Share Git repo setup across tests.** The slowest tests (dispatcher cycle, merger, metrics, PR comments) each create a Git repo in `setup()`. Use the bats file-level fixtures `setup_file()` and `teardown_file()` to create the repo once per file. Reset the repo between tests with `git checkout -- .` or `git clean -fd` instead of initializing it again.

3. **Use Git stubs where possible.** Identify which tests require real Git operations and which only check how commands are constructed. For tests that need only the output of `git log` or `git rev-parse`, mock the Git commands with shell functions that return predefined output.

4. **Reduce subprocess creation.** Use shell functions to mock `timeout`, `gh`, and other external commands when tests do not need to run the commands themselves.

5. **Target: full suite under 90 seconds** with `--jobs 20` (configurable via `AUTOPILOT_TEST_JOBS`). The suite currently takes ~230 seconds. The slowest test in each file should take under 2 seconds.

**Write tests:** This refactoring needs no new tests. Verify that all existing tests still pass. Run `bats --timing` before and after the changes to confirm that the suite runs faster.

---

## Task 101: Auto-resume pipeline when new tasks are added after completion

**Problem:** The pipeline stays in the `completed` state after all tasks finish, even if someone adds tasks to the tasks file. `_handle_completed()` logs "Pipeline completed — all tasks done" without checking the file again. Resuming the pipeline requires a manual edit to `state.json`.

**Implementation:**

In `lib/dispatch-helpers.sh`, update `_handle_completed()` to re-scan the tasks file on each tick:

1. Read `current_task` from state.
2. Find the tasks file and count the tasks.
3. If `current_task <= total_tasks`, log "New tasks detected" and return the pipeline to `pending`.
4. Otherwise, log "Pipeline completed" as before.

When someone adds tasks to the file, the pipeline resumes automatically on the next 15-second tick.

**Write tests:** In `tests/test_dispatcher.bats`, verify that `_handle_completed` returns the pipeline to `pending` when `current_task` is within the task range. Verify that the pipeline stays `completed` when `current_task` exceeds the total task count.

---

## Task 102: Documentation update — cover features added in tasks 90–101

**Goal:** Update all documentation to reflect features and changes introduced in tasks 90–101. Same approach as Task 89 — write as user-facing reference material, not a changelog.

**Files to update:**

1. **`docs/architecture.md`** — Add any lib modules or scripts introduced since task 89. Update the module map. Document new state transitions and pipeline behavior, such as automatic resumption from the completed state and changes to the fixer prompt.
2. **`docs/configuration.md`** — Run `grep -r 'AUTOPILOT_' lib/config.sh` and verify every variable is documented. Add any new config variables introduced in tasks 90–101.
3. **`docs/getting-started.md`** — Update troubleshooting entries and setup instructions if any changed. Document live testing (`autopilot-live-test`) if it was added.
4. **`docs/autopilot-plan.md`** — Update the directory layout, file counts, and any outdated sections. Preserve the existing structure.
5. **`README.md`** — Update the feature list and the file and test counts. Document any new entry points or commands.

**Process:** Read the merged PRs for tasks 90–101 (`gh pr list --state merged --limit 20`) and compare the changes with the current code. Document missing information without repeating what task 89 already covered.

**Write tests:** This documentation update needs no new tests. Existing tests must still pass.

---

## Task 103: Split the 3 largest test files for better parallelism

**Goal:** Optimize test suite wall-clock time by breaking the parallelism ceiling. The full suite must be faster after this change than before. This is the single biggest lever for wall clock time.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement.

**Problem:** `test_dispatcher.bats` (77s sequential, 77 tests), `test_review_entry.bats` (66s, 77 tests), and `test_fixer.bats` (63s, 47 tests) are the critical path. With `--jobs 20`, these files each run on one core while other cores sit idle waiting. No amount of per-test optimization can make a 77s file finish faster than 77s — splitting is required.

**Implementation:**

1. **Split `test_dispatcher.bats` into 2-3 files.** Group tests by functional area or by the function under test. For example, separate pending/implementing handlers from review/fix/merge handlers. Give each file roughly the same number of tests to distribute the work evenly.

2. **Split `test_review_entry.bats` into 2-3 files.** Group by review mode (e.g., cron mode vs standalone mode, or by reviewer lifecycle stage).

3. **Split `test_fixer.bats` into 2 files.** Group tests by fixer behavior. For example, separate tests for starting and configuring the fixer from tests for output and retries.

4. **Preserve shared setup.** Each new file must load the same helpers and use the same `setup_file()`/`setup()` pattern. If the shared setup is not already in a helper file, move it into one such as `tests/helpers/dispatcher_setup.bash`.

5. **Verify parallel distribution.** In the final benchmark run, confirm no single file dominates wall clock time.

**Write tests:** Reorganize the existing tests without adding any. All existing tests must still pass. The test count must stay the same.

---

## Task 104: Move source chains into setup_file() to eliminate per-test re-sourcing

**Goal:** Optimize test suite performance by eliminating redundant `source` overhead. The full suite must be faster after this change than before.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement.

**Problem:** Heavy test files like `test_dispatcher.bats`, `test_review_entry.bats`, and `test_fixer.bats` call `source lib/dispatcher.sh` (which cascades into 5+ modules) in every test's `setup()`. With 77+ tests per file, that's 77 redundant source chains. Bats forks each test from the `setup_file()` process — if libs are sourced there, every test inherits the sourced state via fork with zero re-sourcing cost.

**Implementation:**

1. **Move `source` calls from `setup()` to `setup_file()`.** For the heaviest test files (dispatcher, review_entry, fixer, spec_review, context), move the `source lib/*.sh` calls into `setup_file()`. Each test inherits the sourced functions via bats' fork semantics.

2. **Keep per-test setup in `setup()`.** Things that must be fresh per test — temp dirs, variable cleanup, mock setup — stay in `setup()`. Only the static `source` calls move up.

3. **Verify function availability.** After moving sources to `setup_file()`, confirm that functions are still accessible in tests. Bats forks from the `setup_file()` process, so sourced functions should be inherited.

4. **Apply the change to all test files that source multiple libraries.** Start with the 5 files that take the longest to run sequentially. Then update every other file that sources 2+ library modules in `setup()`.

**Write tests:** Do not add tests for this optimization. All existing tests must still pass. Follow the Benchmarking instructions above.

---

## Task 105: Replace mktemp -d with BATS_TEST_TMPDIR across test suite

**Goal:** Optimize test suite performance by eliminating subprocess overhead from temp directory management. The full suite must be faster after this change than before.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement.

**Problem:** The test suite has ~185 `mktemp -d` calls and ~55 `rm -rf` teardowns. Each `mktemp -d` forks a subprocess. `BATS_TEST_TMPDIR` is a bats built-in that auto-creates a unique directory per test and auto-cleans it — zero forks, zero teardown code. Across ~2000 tests, this eliminates 2000-4000 fork+exec calls.

**Implementation:**

1. **Replace `mktemp -d` with `BATS_TEST_TMPDIR` subdirs.** In `tests/helpers/test_template.bash`, change `_init_test_from_template` to use `BATS_TEST_TMPDIR/project` and `BATS_TEST_TMPDIR/mocks` instead of `$(mktemp -d)`. Remove the `mkdir -p` that `mktemp -d` implicitly provided — `BATS_TEST_TMPDIR` already exists.

2. **Update all test files that use `mktemp -d` directly.** Some files call `mktemp -d` in `setup()` without using the template helper. Replace those calls with `BATS_TEST_TMPDIR/subdir` and use `mkdir -p` as needed.

3. **Remove `rm -rf` teardown calls.** Bats removes `BATS_TEST_TMPDIR` automatically. Remove `rm -rf "$TEST_PROJECT_DIR"` and `rm -rf "$TEST_MOCK_BIN"` from `teardown()` functions. Remove any `teardown()` function that becomes empty.

4. **Verify that tests do not depend on temporary directories from earlier tests.** Bats cleans up `BATS_TEST_TMPDIR` between tests. Confirm that no test reads state from a previous test's temporary directory.

**Write tests:** Do not add tests for this optimization. All existing tests must still pass.

---

## Task 106: Include failing test names in test gate failure logs

**Problem:** When the test gate fails, `_handle_test_gate_result()` in `lib/testgate.sh` logs the last 80 lines of test output (`tail -n 80`). With 2000+ tests, the `not ok` lines for early failures are scrolled past — the log shows only the final passing tests, making it impossible to tell which test actually failed without re-running manually.

**Implementation:**

1. **Extract and log failing test lines separately.** Before logging the tail, grep the full output for `not ok` lines (bats TAP format) and log them explicitly:
   ```bash
   local failures
   failures="$(echo "$output" | grep '^not ok' || true)"
   if [[ -n "$failures" ]]; then
     log_msg "$project_dir" "ERROR" "Failing tests:"
     log_msg "$project_dir" "ERROR" "$failures"
   fi
   ```

2. **Also capture the line after each `not ok`** — bats prints the assertion detail (e.g., `#   '[ "$status" = "pr_open" ]' failed`) on the next line with a `#` prefix. Include these for context.

3. **Keep the existing tail output unchanged.** Log the failing test lines first, then the tail for context.

4. **Apply the same pattern to fixer test output.** Wherever the fixer or test-fixer logs test results, ensure failing tests are extracted and shown prominently.

**Write tests:** In `tests/test_testgate.bats` — verify that when tests fail, the log includes the `not ok` lines explicitly, not just the tail of output.

---

## Task 107: Replace cp -r with git clone --local --shared in test template

**Goal:** Reduce the time `_init_test_from_template` takes. Keep the change only if the full suite runs measurably faster.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement. If not faster, revert and close the task.

**Problem:** `_init_test_from_template()` copies the entire template git repo per test using `cp -r`, which duplicates the `.git/` directory (objects, refs, etc.). `git clone --local --shared` uses hardlinks to object files instead of copying them — near-instant regardless of repo size. With ~2000 tests each doing a `cp -r`, even a few milliseconds saved per copy adds up.

**Implementation:**

1. **Replace `cp -r` with `git clone --local --shared`.** In `tests/helpers/test_template.bash`, change `_init_test_from_template` from:
   ```bash
   cp -r "$_TEMPLATE_GIT_DIR" "$TEST_PROJECT_DIR"
   ```
   to:
   ```bash
   git clone --local --shared -q "$_TEMPLATE_GIT_DIR" "$TEST_PROJECT_DIR"
   ```

2. **Verify that tests still pass and the suite runs faster than the baseline.** If `git clone --local --shared` saves no time or Git startup makes the suite slower, revert the change and close the task as "no improvement."

3. The cloned repository should behave the same as the copied repository. `--shared` shares only the object store. Each clone has its own working tree, so tests that add files, commit changes, or otherwise modify the repository should still pass.

**Write tests:** Do not add tests for this optimization. All existing tests must still pass.

---

## Task 108: Replace subprocess-heavy _unset_autopilot_vars with pure bash

**Goal:** Optimize test suite performance by eliminating subprocess overhead from variable cleanup. The full suite must be faster after this change than before.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement.

**Problem:** `_unset_autopilot_vars()` in `tests/helpers/test_template.bash` starts 3 subprocesses per call (`env | grep | cut`). Every test calls the function in `setup()`, so ~2000 calls × 3 forks start ~6000 unnecessary subprocesses. Bash's `${!PREFIX*}` expansion lists all variable names that match a prefix without starting a subprocess.

**Implementation:**

1. **Replace the subprocess chain with `${!AUTOPILOT_*}`.** In `tests/helpers/test_template.bash`, change `_unset_autopilot_vars` from:
   ```bash
   while IFS= read -r var; do
     unset "$var"
   done < <(env | grep '^AUTOPILOT_' | cut -d= -f1)
   ```
   to:
   ```bash
   local var
   for var in ${!AUTOPILOT_*}; do
     unset "$var"
   done
   ```

2. **Also unset internal `_AUTOPILOT_*` variables between tests.** The configuration code creates tracking variables such as `_AUTOPILOT_CONFIG_SOURCES` and `_AUTOPILOT_ENV_SNAPSHOT` that remain set across tests. Add the following cleanup:
   ```bash
   for var in ${!_AUTOPILOT_*}; do
     unset "$var"
   done
   ```

3. **Unset `CLAUDECODE` and `CLAUDE_CONFIG_DIR`** as before.

**Write tests:** Do not add tests for this optimization. All existing tests must still pass.

---

## Task 109: Optimize log_msg — cache timestamp and throttle log rotation

**Goal:** Reduce subprocess overhead in `log_msg` to speed up production runs and tests. Both the pipeline and the tests use `lib/state.sh`. The full suite must run faster after this change.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement.

**Problem:** Every call to `log_msg()` in `lib/state.sh` forks `date` and runs `wc -l` to check whether to rotate the log. Each fork takes ~2ms. The production pipeline logs hundreds of messages per task cycle. The overhead is especially noticeable in tests, where mocked pipeline operations call `log_msg` thousands of times.

**Implementation:**

1. **Cache the timestamp.** Use the Bash `SECONDS` builtin to detect when the second changes. Fork `date` only when the second changes. Otherwise, reuse the cached timestamp:
   ```bash
   if [[ "${_LOG_LAST_SEC:-}" != "$SECONDS" ]]; then
     _LOG_CACHED_TS="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
     _LOG_LAST_SEC="$SECONDS"
   fi
   timestamp="$_LOG_CACHED_TS"
   ```

2. **Throttle log rotation.** Use a counter to check whether to rotate the log every 1000 messages instead of on every call:
   ```bash
   _LOG_MSG_COUNT=$(( ${_LOG_MSG_COUNT:-0} + 1 ))
   if (( _LOG_MSG_COUNT >= 1000 )); then
     _LOG_MSG_COUNT=0
     _rotate_log "$log_file"
   fi
   ```

3. **Cache the `mkdir -p` check.** Skip `mkdir -p "$log_dir"` if the directory already exists: `[[ -d "$log_dir" ]] || mkdir -p "$log_dir"`.

**Write tests:** Update `tests/test_state.bats` — verify that `log_msg` still produces correctly formatted output. Verify rotation still triggers (may need to adjust test expectations if they check rotation on every call). All existing tests must still pass.

---

## Task 110: Fix PR comment failing tests to grep full output, not just tail

**Problem:** `_read_test_failure_tail()` in `lib/pr-comments.sh` runs `tail -n 30` on the test output log, then searches those 30 lines for `^(not ok|FAIL|error)`. With 2187 tests, the `not ok` lines appear hundreds of lines before the end. The search finds no matches, so the else branch returns the last 30 lines of raw output. The "Failing tests" section of the PR comment shows only passing tests.

Task 106 fixed the pipeline logs in `lib/testgate.sh` but left the PR comments in `lib/pr-comments.sh` unchanged.

**Implementation:**

1. **Grep the full output file for failing tests.** In `_read_test_failure_tail()`, replace the tail-then-grep pattern with a direct grep of the full output file:
   ```bash
   failures="$(grep -A1 '^not ok' "$output_log" | grep -v '^--$' | head -30)" || true
   ```

2. **Keep the tail fallback.** If the output contains no TAP `not ok` lines, show the raw tail as before. This can happen with test frameworks other than Bats.

3. **Apply the same fix to any other PR comment code** that reads test output (e.g., test gate result comments, if separate from fixer result comments).

**Write tests:** In `tests/test_pr_comments.bats` — verify that when test output contains `not ok` lines early in a large output, the PR comment includes those failing test lines, not just the tail.

---

## Task 111: Optimize test suite to under 60 seconds

**Goal:** Run the full test suite in under 60 seconds of wall-clock time with `--jobs 20`.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm the suite is under 60 seconds.

**Problem:** The remaining bottleneck after earlier tasks is tests that still create real git repos, spawn real subprocesses, or do redundant file I/O when a mock would suffice. Every second saved compounds across 3–4 test runs per task. The remaining bottleneck after task 100 is tests that still create real git repos, spawn real subprocesses, or do redundant file I/O when a mock would suffice. Every second saved compounds across 3–4 test runs per task.

**Implementation:**

1. **Fix `test_testgate.bats` first — biggest win.** This file has ~40 inline `git init` + `git commit` calls across ~80 tests, taking 27s sequential. Only ~20 tests actually need a real git repo (SHA verification, worktree creation, run_test_gate pass/fail). The other ~50 are pure logic: exit code constants, detect_test_cmd framework detection, allowlist validation, _run_test_cmd, file I/O for read_test_gate_result, venv detection, etc. Suggested approach: create one template repo in `setup_file()` via `git init -q && git commit --allow-empty -m init -q`, then `cp -r` the template in `setup()` instead of 40 inline inits. The non-git tests get a repo copy too (harmless but fast) — except any test explicitly checking non-git-dir behavior, which needs its own temp dir. Use your own best judgment on the exact approach — this is a suggested direction, not a requirement. Target: this file under 3 seconds.

2. **Optimize other slow test files.** Apply the same template pattern to the following files. Choose the approach that fits each file:
   - `test_git_ops.bats` — 6 inline inits, 53 tests, 32s sequential (~10s savings)
   - `test_dispatcher_cycle.bats` — 3 inits + bare repo, 11 tests, 20s sequential (~8s savings)
   - `test_rebase_cycle.bats` — 3 inits + bare repo, 10 tests, 12s sequential (~5s savings)
   - `test_testgate_edge.bats` — 2 inits, 37 tests, 13s sequential (~3s savings)

3. **Reduce template `cp -r` overhead.** ~1800 tests copy a template repo in `setup()`. Consider making the template as small as possible (single empty commit, no extra files), or using `--reference` / hardlinks where supported. Estimated ~10-15s total overhead across the suite.

4. **Audit remaining slow tests.** Run `bats --jobs 20 --timing tests/` and identify every test that still takes >1 second. The target is zero tests over 1 second.

5. **Eliminate redundant setup.** Tests that re-source all of `lib/*.sh` in `setup()` when they only need one module should source only what they need. Profile `source` time — it may be significant at 2000 tests.

6. **Target: full suite under 60 seconds** with `--jobs 20`. Each individual test should complete in under 500ms.

**Write tests:** Do not add tests for this optimization. All existing tests must still pass. Follow the Benchmarking instructions above.

---

## Task 112: Pre-build specialized git repo templates for remaining integration tests

**Goal:** Optimize test suite performance by eliminating remaining inline git setup in integration test files. The full suite must be faster after this change than before.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement.

**NOTE:** Task 111 already converted most test files to the shared global template pattern and removed most inline `git init` calls. `test_dispatcher_cycle.bats` and `test_rebase_cycle.bats` already have zero inline git inits. Do NOT redo that work. Focus only on remaining opportunities.

**Problem:** `test_git_ops.bats` still has 1 inline `git init` call. Some integration tests create specialized repositories in `setup()`, such as bare remotes or repositories with multiple branches. These tests may run faster if `setup_file()` builds each repository once and each test copies it.

**Implementation:**

1. **Audit remaining inline `git init` calls** across all test files. Replace each call with a template built in `setup_file()` where possible.

2. **For files that need specialized repos** (bare remotes, specific branch structures), build the specialized template once in `setup_file()` and `cp -r` per test instead of rebuilding each time.

3. **Leave files that already use the shared template unchanged** unless further optimization measurably reduces run time.

**Write tests:** Do not add tests for this optimization. All existing tests must still pass. Follow the Benchmarking instructions above.

---

## Task 113: Log test suite wall-clock time in pipeline

**Problem:** The pipeline runs the test suite 2-3 times per task (post-coder, post-fixer, pre-merge) without logging how long each run takes. Every project that uses autopilot, including autopilot itself, needs these timings to set timeouts and track whether tests run faster or slower across tasks.

**Implementation:**

1. **Add `timer_log` calls around `run_test_gate` and `_run_postfix_tests`.** Log the wall-clock time of each suite run with a descriptive label (e.g., `TIMER: test gate (85s)`, `TIMER: post-fix tests (72s)`). Log the time regardless of which test framework the project uses.

2. **Include the test gate timing in the pipeline log.** The existing `TIMER:` format is already parsed by metrics — just add the calls at the right points in `lib/dispatch-handlers.sh` and `lib/postfix.sh`.

3. **Log a test summary alongside the timing.** After the test gate runs, log a one-line summary such as `TEST_GATE: 2191 tests, 2191 passed, 0 failed in 72s`. Call `parse_test_summary` from `lib/test-summary.sh` to extract the pass and fail counts. If the parser does not support the test framework, still log the wall-clock time and exit code.

4. **Record test gate duration in the metrics CSV.** Add a `test_gate_seconds` column to the phase timing CSV to track test duration per task over time.

**Write tests:** Add tests in `tests/test_testgate.bats` or `tests/test_postfix.bats` verifying that the timer log entries are written after test gate runs. Verify the summary line format.

---

## Task 114: Convert remaining test files to nogit template

**Goal:** Optimize test suite performance by switching more test files to the lightweight nogit template. The full suite must be faster after this change than before.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement.

**NOTE:** Task 111 already added `_init_test_from_template_nogit()` to `test_template.bash` and converted several test files to use it. Do NOT redo that work. Focus only on test files still using `_init_test_from_template` that don't actually need git.

**Problem:** Some test files use `_init_test_from_template` to copy the full Git repository even though none of their tests use Git. Switching to `_init_test_from_template_nogit` avoids running `cp -r` on the `.git` directory for each test.

**Implementation:**

1. **Audit test files still using `_init_test_from_template`.** Use grep to find files that call the function. Check whether any test in each file runs Git commands.

2. **Switch non-git test files to `_init_test_from_template_nogit`.** Change a file only if none of its tests need a real Git repository.

3. **Do not modify files already using `_init_test_from_template_nogit`.** Task 111 converted those files.

**Write tests:** Do not add tests for this optimization. All existing tests must still pass. Follow the Benchmarking instructions above.

---

## Task 115: Eliminate remaining real sleep calls that waste test time

**Goal:** Optimize test suite performance by eliminating the last wasted sleep time in production code polling loops. The full suite must be faster after this change than before.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement.

**NOTE:** Task 111 already reduced sleep calls in `test_spec_review_async.bats` (from `sleep 1`/`sleep 2` to `sleep 0.1`) and `test_perf_summary.bats` (from `sleep 5` to `sleep 0.5`). Do NOT redo that work. Focus only on the remaining `sleep 1` in production code.

**Problem:** `_wait_pid_timeout()` in `lib/reviewer.sh` still uses `sleep 1` polling — this burns ~1s per reviewer wait call across ~17 tests in `test_review_entry.bats` (~17s total).

**Implementation:**

1. **Replace `sleep 1` polling in `_wait_pid_timeout` with bash `wait`.** The `wait $pid` builtin blocks until the process exits with zero CPU/sleep overhead. Use a timeout wrapper to preserve the timeout behavior:
   ```bash
   _wait_pid_timeout() {
     local pid="$1" max_seconds="$2"
     # wait is a builtin — returns immediately when process exits
     # timeout wraps it to enforce the deadline
     if timeout "$max_seconds" bash -c "wait $pid" 2>/dev/null; then
       wait "$pid" 2>/dev/null || true
       return 0
     fi
     return 1
   }
   ```
   Choose the implementation that fits the code. Remove the `sleep 1` polling interval so each reviewer wait no longer delays tests by ~1s.

2. **Verify production behavior is preserved.** The `_wait_pid_timeout` timeout must still work correctly for long-running reviewers. Test with both fast-exit (mock) and slow-exit scenarios.

3. **Audit for any other remaining `sleep` calls** in production code (`lib/*.sh`) or test files that burn >0.5s. Eliminate or reduce them.

**Write tests:** Do not add tests for this optimization. All existing tests must still pass. Follow the Benchmarking instructions above.

---

## Task 116: Replace subshell calls with bash builtins in production code

**Goal:** Speed up production code in `lib/*.sh` and `bin/*` by replacing external commands run in subshells with equivalent Bash builtins. Every test runs production code. The full test suite must run faster after this change.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement.

**NOTE:** Task 111 already replaced `$(dirname ...)` with `${var%/*}` in many places. Do NOT redo that work. Focus on the remaining patterns below.

**Problem:** Every test sources production code in `lib/*.sh`. Calls such as `$(cat file)`, `$(date ...)`, `$(basename ...)`, and `$(dirname ...)` each fork a process. Across 2191 tests, even one unnecessary fork per sourced function starts thousands of processes. Task 111 showed that removing subshells from production code saved more time than optimizing the test infrastructure.

**Implementation — make only changes that measurably improve performance:**

1. **`$(cat file)` → `$(<file)`** — 26 calls in lib/. The `$(<file)` form is a bash builtin that reads without forking. Drop-in replacement.

2. **`$(date -u '+%Y-%m-%dT%H:%M:%SZ')` → `printf '%(%Y-%m-%dT%H:%M:%SZ)T' -1`** — 18 calls. The `printf %T` format is a bash builtin (bash 4.2+). This is especially impactful in `log_msg` which runs on every log line.

3. **`$(basename "$path")` → `${path##*/}`** — 8 remaining calls. Pure string manipulation, no fork.

4. **`$(dirname "$path")` → `${path%/*}`** — Replace the 11 calls that task 111 left unchanged.

5. **Audit for other replaceable patterns.** `$(echo ...)` and `$(printf ...)` subshells (39 calls) are often unnecessary — the value can be assigned directly or computed with parameter expansion.

6. **Do NOT change calls that require subshells.** `$(git ...)`, `$(jq ...)`, `$(gh ...)`, and `$(timeout ...)` run external commands that require forking.

**Write tests:** This task only optimizes performance. Do not add tests. All existing tests must still pass. Follow the Benchmarking instructions above.

---

## Task 117: Show test timing and correct test count in PR comments

**Problem:** The pipeline logs test suite wall-clock time and test counts to `pipeline.log` (added in task 113), but this information doesn't appear in the GitHub-visible PR comments. The fixer completion and test failure comments in `lib/pr-comments.sh` show a test summary line (e.g., "Tests: 2191 total, 2191 passed, 0 failed") but don't include the wall-clock duration. Additionally, the test count shown in PR comments can be wrong because `test_gate_output.log` may contain stale output from a previous test run (see task 132).

**Implementation:**

1. **Add wall-clock duration to the test summary in PR comments.** Update `_format_test_failure_body` and `_format_fixer_result_body` in `lib/pr-comments.sh` to include the duration. An example summary is `**Tests: 2191 total, 2191 passed, 0 failed in 72s**`. Pass the duration from `log_test_timing_and_summary` in `lib/test-summary.sh` to the comment builder.

2. **Clear test_gate_output.log before each test run.** Truncate or delete `test_gate_output.log` at the start of `run_test_gate` and `_run_postfix_tests` so the PR comment counts tests only from the latest run.

3. **Pass the test duration from the test gate caller to the PR comment builder.** Pass the duration computed in `dispatch-handlers.sh` and `postfix.sh` to `post_test_failure_comment` and `post_fixer_result_comment` so the comment includes it.

**Write tests:** Add tests in `tests/test_pr_comments.bats` verifying that the test duration appears in the comment body. Add a test that verifies stale output logs are cleared before a new test run.

---

## Task 118: Cache repeated lookups in production code hot paths

**Goal:** Speed up production code by caching values that expensive calls compute repeatedly. The full test suite must run faster after this change.

**Benchmarking:** Run `time bats --jobs 20 tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm improvement.

**Problem:** Each dispatch cycle calls several functions repeatedly with the same arguments. Each call rereads files or runs external commands. Tests simulate dispatch cycles, so the suite repeats this work many times.

**Implementation — make only changes that measurably improve performance:**

1. **Batch `read_state` calls.** `read_state` is called 33 times across `lib/*.sh`, each time running `jq` on `state.json`. Where multiple fields are read in sequence (e.g., reading `status`, `current_task`, and `retry_count` in the same function), read the JSON once with a single `jq` call that extracts all fields.

2. **Cache `get_repo_slug`.** Each of the 16 calls runs `git remote get-url origin`. The repo slug never changes during a pipeline run. Compute it on the first call and store it in a global variable.

3. **Cache `build_branch_name`.** Called 16 times — deterministic for a given task number. Cache the result per task.

4. **Cache `detect_tasks_file`.** Each of the 8 calls scans the filesystem. The tasks file doesn't change during a run.

5. **Cache only values that stay constant throughout a dispatch cycle.** State changes during the cycle, so do not cache `read_state` globally. Batch reads only when a single function needs several fields at once.

**Write tests:** This task only optimizes performance. Do not add tests. All existing tests must still pass. Follow the Benchmarking instructions above.

---

## Task 119: Skip redundant load_config in per-test setup

**Goal:** Reduce CPU time by ~10% (~20s) by skipping the redundant `load_config` call in each test's `setup()`. `setup_file()` loads the config defaults once. Forked test processes inherit those defaults, so the per-test call has no effect.

**Implementation:**

1. **Add a flag to skip one call to `load_config()` in `lib/config.sh`.** At the start of `load_config()`, check for `_AUTOPILOT_SKIP_NEXT_LOAD=1`. If the flag is set, clear it and return immediately. This skips the snapshot, defaults, parse, and restore steps (~128ms per call). Subsequent explicit `load_config` calls run all steps.

2. **Load config in `_create_test_template()` in `tests/helpers/test_template.bash`.** Once the template is ready, whether newly built or already available, call `load_config "$_TEMPLATE_GIT_DIR"` once in `setup_file()` scope so forked test processes inherit the defaults.

3. **Set the skip flag in `_init_test_from_template()` and `_init_test_from_template_nogit()`.** Set `_AUTOPILOT_SKIP_NEXT_LOAD=1` so the per-test `load_config` call returns without loading config. Explicit `load_config` calls in the test body still run all steps.

**Write tests:** This task only optimizes performance. Do not add tests. All existing tests must still pass. Run `time bats --jobs 20 --no-parallelize-within-files tests/` before and after the change to confirm CPU time decreases.

---

## Task 120: Investigate and fix test_launchd 256ms/test overhead

**Goal:** Reduce the per-test cost in `test_launchd.bats` from ~256ms to under 100ms, bringing it in line with the suite average.

**Problem:** `test_launchd.bats` runs 61 tests in 15.6s sequential time — 256ms per test, which is 4x the suite average (~70ms). This file is the critical path for wall-clock time with `--jobs 20`. Something expensive is happening in each test's setup that other files don't do.

**Implementation:**

1. **Profile the per-test setup.** Add timing instrumentation to `test_launchd.bats` setup to identify what's slow — template copy, mock creation, sourcing, or something test-specific (e.g. plist generation, launchctl mocks).

2. **Move expensive setup to `setup_file()`.** Any per-test work that doesn't vary between tests (mock scripts, fixture files, config) should be created once and shared or copied cheaply.

3. **Eliminate unnecessary I/O.** If every test uses heredocs to create temporary files, plist fixtures, or mock scripts, consolidate that work.

**Write tests:** This task only optimizes performance. Do not add tests. All existing tests must still pass.

---

## Task 121: Split fat test files to reduce critical path

**Goal:** Split the two slowest test files so each file takes at most 8 seconds to run sequentially. This shortens the critical path when tests run in parallel.

**Problem:** With `--jobs 20`, the suite takes at least as long as the slowest file. The two slowest files are `test_launchd.bats` (15.6s, 61 tests) and `test_reviewer_posting.bats` (14.0s, 56 tests). Even if all other tests run in parallel, the suite takes at least ~15.6s.

**Implementation:**

1. **Split `test_launchd.bats`** into 2-3 files by logical grouping (e.g. install/uninstall, status/control, config/plist). Target ~8s max per file.

2. **Split `test_reviewer_posting.bats`** into 2 files by logical grouping (e.g. comment creation vs. comment updating, or by reviewer type). Target ~7s max per file.

3. **Verify parallelism improves.** Run `bats --jobs 20 --no-parallelize-within-files --timing tests/` and confirm the critical path dropped.

**Write tests:** Only split the files. Do not add tests. All existing tests must still pass with identical test names and coverage.

---

## Task 122: Add read-only test init tier for zero-copy test setup

**Goal:** Add `_init_test_readonly` to `test_template.bash` that points `TEST_PROJECT_DIR` at the shared template without copying. For tests that only read config, check constants, or validate formats — zero per-test I/O.

**Problem:** Every test runs `cp -rc` (~15-25ms), even if the test only reads config values or validates output formats. With 2191 tests and 20 concurrent workers, these copies cause significant I/O contention.

**Implementation:**

1. **Add `_init_test_readonly()` to `tests/helpers/test_template.bash`.** Set `TEST_PROJECT_DIR` to the shared template directory without copying it. Set up `TEST_MOCK_BIN` and PATH as usual. Set `_AUTOPILOT_SKIP_NEXT_LOAD=1`.

2. **Audit test files for read-only candidates.** Tests that only call pure functions, validate config defaults, check string formatting, or test output parsing are candidates. Tests that write to `TEST_PROJECT_DIR` (state.json, logs, config files) are NOT candidates.

3. **Convert qualifying tests.** Change their setup from `_init_test_from_template` or `_init_test_from_template_nogit` to `_init_test_readonly`. Run the full suite to confirm that tests sharing a directory do not affect one another.

**Write tests:** No new tests — optimization only. All existing tests must still pass. Watch for test pollution: if two tests sharing a readonly dir both write to the same path, they'll corrupt each other.

---

## Task 123: Optimize test suite to under 45 seconds — reduce per-test overhead

**Goal:** Run the full test suite in under 45 seconds of wall-clock time with `--jobs 20`.

**Benchmarking:** Run `time bats --jobs 20 --no-parallelize-within-files tests/` once at the start to record the baseline time. Do NOT re-run the baseline — one measurement is enough. After all changes are complete and tests pass, run it once more to confirm the suite is under 45 seconds.

**Problem:** After tasks 111-122 (subshell elimination, caching, sleep removal, template optimizations, load_config skip, file splitting, read-only tier), the suite should be approaching 45 seconds. The remaining overhead is per-test `cp -r` cost, mock script file creation via heredocs, and any remaining subprocess spawning. This task is the final push to get under 45 seconds. Only implement changes that measurably improve wall-clock time — benchmark before and after each change.

**Implementation:**

1. **Reduce per-test `cp -r` cost.** Tests copy the template repo ~1800 times. Limit the template to a single empty commit and no extra files. On systems that support `cp -al`, consider using hard links to copy the template at nearly zero cost.

2. **Consolidate mock creation.** If tests use heredocs in `setup()` to write identical mock scripts, create the scripts once in `setup_file()`. Copy or reference them in the tests. Avoid per-test file I/O for mocks that stay the same across tests.

3. **Audit remaining slow tests.** Profile with `bats --jobs 20 --timing tests/` and fix any remaining outliers.

4. **Target: full suite under 45 seconds** with `--jobs 20`. Use the Benchmarking instructions above.

**Write tests:** This task only optimizes performance. Do not add tests. All existing tests must still pass. Follow the Benchmarking instructions above.

---

## Task 124: Push branch and create PR before coder starts

**Problem:** The coder runs locally for up to 45 minutes (or longer with the new 90-minute timeout) before the dispatcher pushes the branch and creates a PR. During that time there's zero visibility into what the coder is doing — no PR to watch, no commits on GitHub, no way to diagnose issues without SSH-ing into the machine. If the coder times out, you only find out after the full timeout elapses.

**Implementation:**

1. **Push branch immediately after creation.** In `lib/dispatch-handlers.sh` (or wherever `create_task_branch` is called for the `pending` handler), push the branch to the remote right after creating it: `git -C "$worktree_dir" push -u origin "$branch_name"`.

2. **Create a draft PR before spawning the coder.** After pushing the empty branch, create a draft PR with `gh pr create --draft --title "Task N: ..." --body "Implementation in progress"`. Store the PR number in state immediately so fixer comments and other pipeline features work from the start.

3. **Push each commit with a post-commit hook.** Install a Claude Code hook in the coder's settings.json alongside the existing lint and test hooks. Run `git push` after each commit so the PR shows the commit immediately. Use `git push --no-verify` to avoid hook recursion.

4. **Mark the draft PR ready when the coder finishes.** After the coder completes or times out, run `gh pr ready "$pr_number"` before starting reviews. Reviewers still see a "ready" PR.

5. **Handle retries.** When the coder retries, reuse the existing branch and PR. Ensure the branch is pushed and the PR stays in draft during retries.

**Write tests:** In `tests/test_dispatcher.bats` — verify that the branch is pushed and draft PR is created before the coder spawns. Verify commits are pushed via hook. Verify draft is converted to ready after coder completes.

---

## Task 125: Fix wall-clock and test-time metrics for agent phases

**Problem:** The `wall` field in agent timing metrics only captures Claude's internal process time, not the actual elapsed wall-clock time including subprocess calls (test suite runs via hooks, test gates, postfix verification). This makes metrics unreliable — a coder phase that takes 36 minutes of real time reports `wall=3s`. The test suite is the dominant time cost in the pipeline but is completely invisible in metrics.

**Implementation:**

1. **Fix wall-clock timing.** In `lib/metrics.sh` (or wherever timing is captured), record wall time as the difference between start and end timestamps using `date +%s` (epoch seconds) around the actual `run_claude` / `run_agent_with_hooks` call. This captures the full elapsed time including hook-triggered test runs, not just Claude's internal duration.

2. **Record test suite duration separately.** In `lib/testgate.sh` (`run_test_gate`), record the wall-clock duration of each test suite invocation and write it to a metrics line: `METRICS: test_suite task N — wall=Ns exit=E tests_total=T tests_passed=P`. Do the same for postfix verification in `lib/postfix.sh` and any hook-triggered test runs.

3. **Include test time in phase summaries.** In the phase timing line (`METRICS: phase timing task N`), add a `test=Ns` field that sums all test suite durations for that task. Example: `phase timing task 94 — impl=1080s test=720s fixing=540s merging=26s total=4320s`.

4. **Fix the phase timer.** The timer currently reports `impl=0s` for all phases. Find the cause and fix the timer so it records elapsed time in each state (`implementing`, `pr_open`, `reviewed`, `fixing`, `merging`).

**Write tests:** In `tests/test_metrics_timing.bats`, mock `date +%s` to return controlled values. Verify that the recorded wall-clock time equals the elapsed time. Verify that the metrics record test suite duration and that phase summaries include test time.

---

## Task 126: Fail-fast when fixer produces no output

**Problem:** When the fixer agent times out or crashes, it produces 0 turns and no output (`wall=0s api=0s turns=0`). The pipeline still runs the full postfix test suite (~4 min). The tests fail because the fixer changed no code. The pipeline then starts another fixer cycle. Each empty run costs ~15 min across the fixer timeout, postfix tests, and the next cycle's test gate. On task 98, two empty runs cost 30 min.

**Implementation:**

1. **Detect empty fixer output.** In `lib/dispatch-handlers.sh`, after the fixer returns, check if the fixer produced any commits by comparing `git rev-parse HEAD` in the worktree against `sha_before_fix`. If HEAD hasn't moved and the fixer exit code is non-zero (timeout/crash), skip postfix verification entirely.

2. **Skip postfix on empty fixer.** When the fixer produced no commits and failed, log a warning (`"Fixer produced no output — skipping postfix verification"`) and go straight to the retry/exhaustion logic. Still post the fixer result comment (it already says "No new commits from fixer") so the PR has visibility.

3. **Count the run as a failed fixer attempt.** Increment `test_fix_retries` as usual so the pipeline moves on when it exhausts the retries.

**Write tests:** In `tests/test_fixer.bats` or a new `tests/test_fixer_failfast.bats`, verify that the pipeline skips postfix verification when the fixer makes no commits and exits with a non-zero code. Verify that the pipeline still posts the fixer result comment and increments the retry count.

---

## Task 127: Diagnose and fix empty fixer runs

**Problem:** Fixers sometimes produce 0 turns and 0 output — they time out or crash without doing any work. This has happened repeatedly (tasks 95, 98) and wastes entire fixer cycles. The root cause is unclear: the fixer might be receiving a malformed prompt, hitting an auth issue that isn't surfaced, or the Claude process might be hanging on startup.

**Implementation:**

1. **Add fixer startup logging.** Before spawning the fixer in `lib/fixer.sh`, log the prompt size in bytes and estimated tokens. After the fixer returns, log the exit code, output file size, and whether the output file contains valid JSON. This makes it possible to distinguish "fixer timed out mid-work" from "fixer never started."

2. **Capture and preserve fixer stderr.** The pipeline writes the fixer's stderr (Claude CLI diagnostics) to `${output_file}.err` and immediately deletes the file. When the fixer produces 0 output, copy the file to `.autopilot/logs/fixer-task-N-stderr.log` before cleanup so the diagnostics remain available.

3. **Check the fixer prompt and config directory before startup.** Verify that the prompt is non-empty. If a config directory is set, verify that it exists. If the prompt is empty, log an error and skip starting the fixer to avoid waiting for a timeout.

4. **Retry with backoff on empty output.** When a fixer produces 0 output, wait 30 seconds before the next attempt. Rate limiting or an authentication token refresh may cause a temporary failure. Log the retry delay.

**Write tests:** In `tests/test_fixer.bats`, verify that the pipeline preserves fixer stderr on empty output. Verify that it detects an empty prompt before starting the fixer and applies the retry delay after empty output.

---

## Task 128: Document supported project types and test/lint configuration

**Goal:** Add a `docs/project-types.md` reference documenting which languages/frameworks are auto-detected and which require manual configuration. Update `docs/configuration.md` and `README.md` to link to it.

**Content to document:**

1. **Auto-detected test frameworks** — List the commands `_auto_detect_test_cmd` detects and the files it checks. These are pytest (`conftest.py` or `pyproject.toml`), npm test (scripts.test in `package.json`), bats (`tests/*.bats`), and make test (the test target in `Makefile`). Explain detection order and precedence.

2. **Auto-detected lint commands** — Autopilot currently detects only `make lint` when the Makefile defines a `lint:` target. Otherwise, the lint hook does nothing.

3. **Manual configuration for unsupported languages** — Include a table of `AUTOPILOT_TEST_CMD` and `AUTOPILOT_LINT_CMD` examples for common frameworks that Autopilot does not detect. Cover Ruby (`bundle exec rspec`), Rust (`cargo test`), Go (`go test ./...`), Java (`./gradlew test` or `mvn test`), and Jest (`npx jest`).

4. **Test output parsing** — note that test summary parsing (pass/fail counts in PR comments) currently recognizes bats TAP output and pytest output. Other frameworks will show raw output without structured counts. Document `AUTOPILOT_TEST_CMD` as the override for any project.

5. **Lint configuration** — Explain that the lint hook does nothing if `make lint` is unavailable. Show how to set a custom lint command.

**Write tests:** This task changes only documentation. Do not add tests. Existing tests must still pass.

---

## Task 129: Auto-detect lint and test commands for more languages

**Problem:** The test gate auto-detects pytest, npm test, bats, and make test. Lint detection only checks for `make lint`. Projects using Ruby, Rust, Go, Java, or standalone linters like ruff/eslint require manual `AUTOPILOT_TEST_CMD` configuration. The pipeline should work out of the box for common project types.

**Implementation:**

1. **Expand test auto-detection** in `lib/testgate.sh` `_auto_detect_test_cmd()`. Add detection for:
   - **Rust:** `cargo test` (detected via `Cargo.toml`)
   - **Go:** `go test ./...` (detected via `go.mod`)
   - **Ruby:** Detect `bundle exec rspec` if both `Gemfile` and the `spec/` directory exist. Detect `bundle exec rake test` if `Rakefile` exists.
   - **Java/Gradle:** `./gradlew test` (detected via `gradlew`)
   - **Java/Maven:** `mvn test` (detected via `pom.xml`)

2. **Expand lint auto-detection** in `lib/hooks.sh` `_build_lint_command()`. Add detection for:
   - **Python:** Detect `ruff check .` if `ruff.toml` exists or `pyproject.toml` contains `[tool.ruff]`. Detect `flake8` if `.flake8` exists or `setup.cfg` contains `[flake8]`.
   - **Node:** `npx eslint .` (detected via `.eslintrc*` or `package.json` with `eslint` in devDependencies)
   - **Rust:** `cargo clippy` (detected via `Cargo.toml`)
   - **Go:** `golangci-lint run` (detected via `.golangci.yml`)
   - **Ruby:** `bundle exec rubocop` (detected via `.rubocop.yml`)
   - Fall back to `make lint` then no-op as before.

3. **Update the allowlist** in `lib/testgate.sh` to include the new commands (`cargo`, `go`, `bundle`, `gradlew`, `mvn`, `ruff`, `flake8`, `golangci-lint`, `rubocop`).

**Write tests:** In `tests/test_testgate.bats` and `tests/test_hooks.bats`, create the marker files for each new language (e.g., `Cargo.toml`, `go.mod`) in the test project directory. Verify that Autopilot detects the expected command.

---

## Task 130: Parse test summaries from all major test frameworks

**Problem:** Task 99 added test summary parsing (pass/fail counts, duration) for PR comments, but it only recognizes bats TAP output (`ok`/`not ok` lines) and pytest output. Projects using rspec, cargo test, go test, jest, mocha, JUnit, or other frameworks get raw output with no structured summary. The PR comment just shows "Tests: unknown" instead of useful counts.

**Implementation:**

1. **Add parsers for common test output formats** in the test summary module (likely `lib/test-summary.sh` or wherever task 99 put the parsing logic). Each parser extracts: total tests, passed, failed, duration. Parsers to add:
   - **Jest/Vitest:** `Tests: 5 passed, 2 failed, 7 total` and `Time: 3.42 s`
   - **RSpec:** `10 examples, 2 failures` and optional `Finished in 1.23 seconds`
   - **Go test:** `ok  pkg/foo 0.123s`, `FAIL pkg/bar 0.456s`, and `--- FAIL:` lines
   - **Cargo test:** `test result: ok. 15 passed; 2 failed; 0 ignored` and `finished in 1.23s`
   - **JUnit/Maven:** `Tests run: 10, Failures: 2, Errors: 1, Skipped: 0`
   - **Generic TAP:** already handled (bats uses TAP), but ensure TAP from other runners works too

2. **Use the detected test command to select the parser.** The test gate gets the command from `detect_test_cmd` or `AUTOPILOT_TEST_CMD`. Pass the command to the summary parser so it runs only the matching parser. If the command starts with `cargo`, use the cargo parser. If it starts with `pytest`, use the pytest parser. Try all parsers only if the command is custom or unrecognized.

3. **Show the last 10 lines if no parser matches.** Display those lines unchanged with "Tests: completed (no structured output detected)". Never show "unknown" without context.

**Write tests:** In `tests/test_test_summary.bats`, provide sample output from each framework and verify that the parser extracts the expected counts and duration.

---

## Task 131: Configurable reviewer mode — allow interactive reviews

**Problem:** Reviewers currently run in `--print` mode only (hardcoded in `lib/reviewer.sh`). They receive the diff via stdin and output their findings in a single pass. This is fast and cheap, but the reviewer cannot explore the repo, read related files, or check test coverage — it can only see the diff. For complex changes, an interactive Claude Code session would produce deeper reviews.

**Implementation:**

1. **Add the `AUTOPILOT_REVIEWER_INTERACTIVE` config variable.** The default is `false`. When the variable is `false`, reviewers continue to use `--print` mode. When it is `true`, reviewers run as interactive Claude Code sessions and can use tools to explore the repo.

2. **Modify `_run_single_reviewer` in `lib/reviewer.sh`.** When interactive mode is enabled, instead of `--print` with diff on stdin, pass the diff as part of the prompt and omit `--print` so Claude gets full tool access. The reviewer should still run in the worktree directory so it has access to the codebase.

3. **Keep the timeout.** Interactive reviews take longer. Consider setting a separate timeout for interactive reviews with `AUTOPILOT_TIMEOUT_REVIEWER_INTERACTIVE` (default: 300s).

4. **Per-persona override.** Allow each persona to enable interactive mode with a frontmatter flag in its `.md` file (e.g., `interactive: true`). Some reviewers can then use the faster print mode while others use tools to examine the repo.

**Write tests:** In `tests/test_reviewer.bats` — verify that when `AUTOPILOT_REVIEWER_INTERACTIVE=true`, the reviewer runs without `--print`. Verify default is `--print` mode. Verify per-persona override works.

---

## Task 132: Fix fixer PR comment showing stale test results and missing duration

**Problem:** The fixer PR comment has two bugs when worktrees are enabled (`AUTOPILOT_USE_WORKTREES=true`, the default).

1. **Missing test duration.** The fixer comment shows test counts without a duration (e.g., "Tests: 2205 total, 2205 passed, 0 failed" with no "in Ns" suffix). `_run_postfix_tests` writes `test_gate_duration` to the **worktree's** `.autopilot/` directory (`$task_dir`). `post_fixer_result_comment` looks for the file in the **project root's** `.autopilot/` directory (`$project_dir`), where the file does not exist.

2. **Stale test output.** The fixer comment gets its counts from `test_gate_output.log` from the background test gate (`run_test_gate_background`). The background test gate writes to `$project_dir/.autopilot/test_gate_output.log`. The postfix test run writes to `$task_dir/.autopilot/` and never clears the background log. The counts happen to match because both runs use the same test suite. If the background test gate ran against older code, the comment can show "✅ Passed" with "43 failed".

**Root cause:** Directory mismatch. The code path is:
- `_handle_fixer_result` passes `$project_dir` to `post_fixer_result_comment`
- `run_postfix_verification` resolves `$task_dir` via `resolve_task_dir` (worktree path)
- `_run_postfix_tests "$task_dir"` writes artifacts to `$task_dir/.autopilot/`
- `_parse_test_summary_from_log "$project_dir"` reads from `$project_dir/.autopilot/`
- These are different directories when worktrees are enabled.

**Implementation:**

1. **Pass `$task_dir` to the PR comment builder.** Have `run_postfix_verification` return the worktree path or have `_handle_fixer_result` resolve it. Pass the path to `post_fixer_result_comment` / `_parse_test_summary_from_log` so they read the artifacts from the directory where the postfix tests wrote them. Alternatively, copy the artifacts from `$task_dir/.autopilot/` to `$project_dir/.autopilot/` after the postfix tests finish.

2. **Clear stale artifacts at `$project_dir/.autopilot/`.** Before the postfix tests run, clear `test_gate_output.log` and `test_gate_duration` so the comment builder cannot read stale data from the background test gate.

3. **Add `persist_test_gate_duration` to `run_test_gate_background`.** The background test gate never writes a duration file. Add the call so the initial test gate run also records its duration.

**Write tests:** Add tests in `tests/test_pr_comments.bats` — verify that the fixer result comment includes test duration. Test the worktree case: postfix tests write to `$task_dir/.autopilot/`, PR comment reads the correct artifacts. Test that stale output from background test gate is not used.

---

## Task 133: Investigate — save_task_test_output reads from wrong directory in worktree mode

**Problem (suspected):** In `_handle_test_fixing` (`lib/dispatch-handlers.sh`), `run_test_gate "$task_dir"` writes `test_gate_output.log` to `$task_dir/.autopilot/`, but `save_task_test_output "$project_dir"` reads from `$project_dir/.autopilot/`. When worktrees are enabled, these are different directories. The test output may never be found, meaning fixer/test-fixer agents receive no test output context in their prompt.

**Investigation:** Trace the full code path from `_handle_test_fixing` through `run_test_gate`, `save_task_test_output`, and into the fixer/test-fixer prompt construction. Verify whether the test output log is read from the correct directory. Check whether `save_task_test_output` vs `save_task_test_output_raw` changes the behavior. Check recent PRs for evidence of fixers receiving empty or missing test output. If the bug exists, fix the directory mismatch. If it does not exist (e.g., the code path has been refactored), document why.

**Write tests:** If the bug exists, add a test verifying that the fixer prompt includes the test run's output when worktrees are enabled.

---

## Task 134: Investigate — run_fix_tests agent spawns in wrong directory in worktree mode

**Problem (suspected, critical):** In `run_fix_tests` (`lib/postfix.sh`), `_AGENT_WORK_DIR` is never set before calling `_run_agent_with_hooks`. Both `run_coder` (coder.sh:184) and `run_fixer` (fixer.sh:355) set `_AGENT_WORK_DIR="$work_dir"` to ensure Claude `cd`s into the worktree. But `run_fix_tests` omits this, so `_run_agent_with_hooks` defaults to `$project_dir` and the Claude agent runs in the project root (main branch) instead of the worktree (task branch). The fix-tests agent cannot see the task's code changes and any fixes go to the wrong branch.

**Investigation:** Verify the code path: confirm `run_fix_tests` does not set `_AGENT_WORK_DIR`. Confirm `_run_agent_with_hooks` (`lib/claude.sh`) defaults `work_dir` to `$project_dir` when `_AGENT_WORK_DIR` is unset. Check whether `run_fix_tests` receives `$project_dir` or `$task_dir` from its caller (`run_postfix_verification`). Check recent PRs for evidence of fix-tests agents failing or producing nonsensical output. If the bug exists, add `_AGENT_WORK_DIR` and resolve the correct worktree path. If it does not exist (e.g., the caller passes `$task_dir` as `$project_dir`), document why.

**Write tests:** If the bug exists, add a test verifying that `run_fix_tests` spawns the Claude agent in the worktree directory, not the project root.

---

## Task 135: Investigate — fix-tests hooks point at wrong directory in worktree mode

**Problem (suspected):** Because `run_fix_tests` does not set `_AGENT_WORK_DIR` (see task 134), `_run_agent_with_hooks` computes `work_dir=$project_dir` and calls `install_hooks "$project_dir"`. The hook commands (`_build_lint_command`, `_build_test_command`, `_build_push_command` in `lib/hooks.sh`) embed `cd '$project_dir'`, so lint, test, and push hooks all run against the project root instead of the worktree. Tests pass/fail against the wrong codebase, and pushes go to the wrong branch.

**Investigation:** Trace the hook installation path from `run_fix_tests` → `_run_agent_with_hooks` → `install_hooks`. Verify that the `cd` path in each hook command uses the directory passed to `install_hooks`. Check whether the hooks use the embedded path or whether Claude's own working directory overrides it. If the bug exists, it's fixed by fixing task 134 (setting `_AGENT_WORK_DIR`). If hooks behave correctly regardless (e.g., Claude's cwd takes precedence), document why.

**Write tests:** If the bug exists, add a test verifying that hooks installed during `run_fix_tests` point at the worktree, not the project root.

---

## Task 136: Investigate — post_test_failure_comment reads test output from wrong directory

**Problem (suspected):** In `_handle_test_fixing` (`lib/dispatch-handlers.sh`), `run_test_gate "$task_dir"` writes test output to `$task_dir/.autopilot/`. Then `post_test_failure_comment "$project_dir"` reads from `$project_dir/.autopilot/`. The test failure PR comment may show no test output or stale data from a previous run.

**Investigation:** Trace the calls from `_handle_test_fixing` through `post_test_failure_comment` → `_build_test_failure_comment` → `_parse_test_summary_from_log`. Verify which directory the code reads the test output log and duration file from. Check failure comments on recent PRs with failed tests for missing or incorrect test output. If the bug exists, pass `$task_dir` to the comment builder to fix the directory mismatch. Otherwise, document why the bug does not occur.

**Write tests:** If the bug exists, add a test verifying that test failure PR comments include the correct test output when worktrees are enabled.

## Task 137: Fix spec compliance reviewer — diagnose and fix silent failures

**Problem:** The "every 5 PRs" spec compliance reviewer (`lib/spec-review.sh`, `lib/spec-review-async.sh`) runs but produces no output. It starts, reads the spec file, exits 0 after ~16 seconds, but never logs "Spec review completed after task N" — meaning it never reaches or completes the Claude call. No spec review output files exist in `.autopilot/logs/`. The last GitHub issue it created was after task 30 (issue #34); it has silently done nothing for tasks 35–136.

**Investigation:**
1. Check `AUTOPILOT_SPEC_REVIEW_CONFIG_DIR` and `AUTOPILOT_CODER_CONFIG_DIR` — both are unset. The Claude call in `_run_spec_review_claude` may fail without auth config, but errors are swallowed because the background subshell uses `set +e`.
2. The background subshell in `run_spec_review_async` captures the exit code but not stderr. If `run_claude` fails, `_run_spec_review_claude` logs an error. If the subshell exits immediately afterward, `log_msg` may not flush the error to the pipeline log.
3. Test by running `run_spec_review` synchronously (not async) with `AUTOPILOT_SPEC_REVIEW_CONFIG_DIR` set to the coder's config dir, and check if it produces output.

**Fix:** Ensure the spec review has valid Claude authentication by falling back to a working config directory. Log a message when the Claude call starts and another immediately after it returns so failures are visible. If `config_dir` is empty, log a warning and skip the review. Write a test verifying that `run_spec_review` logs completion when given valid inputs.

## Task 138: Add stderr capture for background spec review

**Problem:** The background spec review subshell in `run_spec_review_async` (`lib/spec-review-async.sh`) captures the exit code to a `.exit` file but discards all stderr. When the Claude call or any other step fails, the error messages are invisible — they go to the subshell's stderr which is inherited from the parent but may not reach the pipeline log.

**Implementation:**
1. Redirect the background subshell's stderr to `.autopilot/logs/spec-review-stderr-task-N.log`.
2. If the background process exits with a non-zero status, have `check_spec_review_completion` log the last 20 lines of the stderr file as a WARNING.
3. Clean up stderr log files older than 5 runs.
4. Write tests verifying that a failure creates the stderr file, the completion check logs stderr on error, and cleanup removes old files.

## Task 139: Auto-retry on draft PR creation failure

**Problem:** `_push_and_create_draft_pr` in `lib/dispatch-helpers.sh` is best-effort — if it fails, the pipeline continues without a PR. Before the fix in commit `a039a7f`, this caused a critical bug: the stale `pr_number` from the previous task leaked into the new task's state, causing the coder to push to an already-merged PR. The fix clears `pr_number` on task advance, but the draft PR creation failure itself is still not retried — the pipeline just logs a warning and moves on, creating the PR after the coder finishes instead.

**Implementation:**
1. In `_push_and_create_draft_pr`, add a single retry with a 5-second delay if the initial `create_draft_pr` call fails. Log each attempt.
2. If the push itself fails (not just PR creation), retry the push once before giving up.
3. If both retries fail, ensure state explicitly has `pr_number` set to empty string (defensive, since `_advance_task` now clears it, but protects against edge cases on retry_count >= 1 where advance isn't called).
4. Write tests verifying that the pipeline retries failed PR creation, `pr_number` is empty after all retries fail, and a successful second attempt stores the new PR's number.

## Task 140: Auto-detect and inject project.md into agent context

**Objective:** When a `project.md` file exists in the project root, autopilot should automatically include it in every agent's context — coder, fixer, reviewer, and merger. This gives agents high-level understanding of what the system does, complementing CLAUDE.md (which covers how to write code) and the task description (which covers what to do now). No configuration needed — if the file exists, it's used.

**Suggested path:** The session cache already collects CLAUDE.md and context files via `_collect_context_paths` in `lib/session-cache.sh`. Add `project.md` detection there, between CLAUDE.md and the configured context files. The coder prompt in `lib/coder.sh` also explicitly lists context files via `_build_context_section` — include `project.md` there too, above other context files. The session cache content hash should incorporate `project.md` so the cache invalidates when it changes.

**Tests:** Verify `_collect_context_paths` includes `project.md` when present and omits it when absent. Verify the content hash changes when `project.md` content changes. Verify `_build_context_section` lists `project.md` in the coder prompt.

## Task 141: Documentation update — cover features added in tasks 103–140

**Objective:** Review all PRs merged since task 102, the last documentation update. Update README.md and docs/ to describe the current project. The README should explain what autopilot does and how to install, run, and test it. The docs should cover new user-facing features, configuration options, and behavior changes since task 102.

**Suggested path:** Run `gh pr list --state merged` to find all PRs from tasks 103–140. Read each PR title and description to identify user-facing changes. Check whether the docs need updates for test optimization features, worktree mode, draft PR creation, configurable reviewer mode, automatic detection of test and lint commands, test framework parsing, project.md support, and the spec compliance reviewer. Update README.md and the relevant files in docs/. Describe what autopilot users need to know and omit internal implementation details.

## Task 142: Skip draft PR creation when branch has no commits ahead of base

**Objective:**

When `_push_and_create_draft_pr` runs in `_handle_pending`, the task branch has just been created from main with zero new commits. GitHub rejects the draft PR creation ("No commits between main and branch"), which always fails. The retry loop with `sleep 5` wastes ~11-13 seconds per tick, and on projects where the cron interval is 15 seconds, this causes the tick to run so long that the next cron tick overlaps before the state transitions to `implementing` — creating an infinite loop where the coder never spawns.

Before creating a draft PR, check whether the task branch has any commits ahead of the base branch. If it has zero commits ahead, skip both the push and PR creation. Log that both were skipped. The pipeline will create the draft PR after the coder makes commits.

**Tests:** `tests/test_dispatch_helpers.bats`

- The pipeline skips draft PR creation when the task branch has no commits ahead of the base branch
- The pipeline proceeds with draft PR creation when the task branch has commits ahead of the base branch

## Task 143: Prevent dispatch tick overlap when draft PR retry exceeds cron interval

**Objective:**

The draft PR retry logic (`_push_and_create_draft_pr` with `sleep 5` between attempts) can take 11-13 seconds total. When the cron tick interval is 15 seconds, this leaves almost no time for the rest of `_handle_pending` to complete before the next tick starts. If the lock expires or the next tick starts before `update_status "implementing"` is written, both ticks race on the same task.

Fix: the draft PR creation should respect a time budget so it never consumes more than a fraction of the tick interval. One approach is to remove the sleep between retries and attempt only once (the retry was added in task 139 but causes more harm than good when the failure is deterministic). Another approach is to write `implementing` status *before* the draft PR attempt, so even if it takes long, the next tick won't re-enter `_handle_pending`. The second approach changes the state machine ordering — evaluate which is safer.

**Tests:** `tests/test_dispatch_helpers.bats`

- State transitions to `implementing` even when draft PR creation fails
- The coder starts even if draft PR creation times out

## Task 144: Doctor and start should verify scheduler is installed

**Objective:**

`autopilot-doctor` should check whether the pipeline scheduler is active for the current project. On macOS, verify that the launchd agents are loaded and their plist files reference the project directory. On Linux, check for crontab entries that reference the project. If no scheduler is found, doctor should report FAIL and instruct the user to run `autopilot-schedule`.

`autopilot-start` requires all doctor checks to pass. Currently, all checks can pass even when no scheduler runs the pipeline. Removing the PAUSE file then gives the user no indication that the pipeline is idle. If the new scheduler check fails in interactive mode, `autopilot-start` should offer to run `autopilot-schedule`. In non-interactive mode, it should print the command and exit with an error.

**Tests:** `tests/test_doctor.bats` (or new file if needed)

- Reports FAIL when no launchd agents reference the project directory (macOS)
- Reports FAIL when no crontab entries reference the project directory (Linux)
- Reports PASS when matching scheduler entries are found

## Task 145: Fix _compute_hash crash under launchd PATH

**Objective:**

`_compute_hash` in `lib/dispatch-handlers.sh` crashes the entire dispatch tick under `set -euo pipefail` when run via launchd. The function tries `command -v md5` (fails — `/sbin/` not in launchd PATH), falls through to `md5sum` (also not in PATH), and the pipeline dies at line 219 before ever reaching `update_status "implementing"`. This causes an infinite restart loop where the coder never spawns. The same function is used in `lib/session-cache.sh` for content hashing.

The function was written in task 71 for cross-platform support: `md5` on macOS, `md5sum` on Linux. Both exist on their platforms but `/sbin/` is not in the minimal PATH that `autopilot-schedule` sets in launchd plists.

Fix both sides: make `_compute_hash` resilient to minimal PATH environments by checking absolute paths (`/sbin/md5` on macOS) as fallbacks, and add `/sbin` to the PATH in the launchd plist template in `autopilot-schedule`. Also add a doctor check that verifies `md5` or `md5sum` is reachable — if neither is found, report FAIL with a clear message.

**Tests:** `tests/test_dispatch_helpers.bats`

- `_compute_hash` produces output when `md5` is not on PATH but `/sbin/md5` exists
- `_compute_hash` produces output when only `md5sum` is available
- Doctor reports FAIL when neither `md5` nor `md5sum` is reachable

## Task 146: README installation instructions

**Objective:**

The README does not clearly explain how to install autopilot so its commands are on PATH. Users who clone the repo and run `autopilot-init` directly get "command not found". Put the installation steps near the top of the README. Users need to clone the repo, run `make install`, and ensure `~/.local/bin` is on PATH.

**Suggested path:**

Add a clear "Installation" section near the top of README.md covering: clone the repo, run `make install` (which symlinks binaries to `~/.local/bin`), add `~/.local/bin` to PATH if not already there. Include the shell command to add it to `~/.zshrc` or `~/.bashrc`. Then describe the quick start: `cd your-project && autopilot-init && autopilot-start`.

**Tests:** No automated tests are needed for this documentation-only change.

## Task 147: Fixer crash recovery should retry as fixer, not full coder

**Objective:**

When the fixer agent crashes or the dispatch tick exits unexpectedly in the `fixing` state, crash recovery resets the pipeline to `pending`. The full coder then spends 15-45 minutes repeating work that is already committed, even when the fixer only needed to address a few review comments. Retry the fixer at least once before rerunning the full coder.

Currently `_handle_fixing` is just `_handle_crash_recovery "$1" "fixing"` which unconditionally resets to pending. Instead, it should check how many fixer attempts have been made. On the first crash, retry as `reviewed` (which re-enters `_handle_reviewed` and spawns a new fixer). Only after repeated fixer failures should it fall back to the full coder via `pending`.

**Tests:** `tests/test_dispatch_handlers.bats`

- First fixer crash retries as fixer (state goes to `reviewed`, not `pending`)
- After the second consecutive fixer crash, the pipeline sets the state to `pending` and reruns the full coder
- Fixer retry counter resets on successful fix

## Task 148: Fix RAM disk contention when multiple worktrees run tests concurrently

**Objective:**

`make test` creates a RAM disk at `/Volumes/AutopilotTests` using `hdiutil attach` and `diskutil erasevolume`. When two worktrees (e.g. task-100 and task-147) run `make test` concurrently, the second `diskutil erasevolume` hangs indefinitely because the first run already uses the volume name `AutopilotTests`. This blocked task 147 for over 2 hours until someone intervened.

The Makefile uses a hardcoded RAM disk volume name without locking or assigning a unique name to each run.

1. **Unique volume names per invocation:** Use a unique volume name like `AutopilotTests-$$` (PID) so concurrent test runs don't collide on the volume name.
2. **Timeout on diskutil:** Set a timeout (e.g. 10 seconds) for `diskutil erasevolume` so a conflict cannot block the call indefinitely. If the call times out, run the tests on disk.
3. **Clean up stale volumes:** When tests start, detect and detach orphaned `AutopilotTests*` RAM disks that no active bats process is using.

**Tests:** `tests/test_concurrent_gate.bats` or new file

- Two concurrent `make test` invocations don't deadlock
- RAM disk creation falls back gracefully when volume name conflicts
- Tests still pass when RAM disk setup is skipped

## Task 149: Add `autopilot-schedule --list` to show installed scheduler agents

**Objective:**

There is no way to see which autopilot scheduler agents are installed, which projects they point to, which accounts they use, or whether they're running. `launchctl list | grep autopilot` shows labels but not the project paths or account mappings. Users need a quick way to see the full picture.

Add a `--list` flag to `autopilot-schedule` that lists all installed autopilot launchd agents. For each agent, show the label, project directory, account number, CLAUDE_CONFIG_DIR, interval, and current status (running PID or stopped). On Linux, show the equivalent crontab entries.

Switching accounts (e.g. from `--account 1` to `--account 2`) leaves old agents with different labels installed. Before installing new agents, `autopilot-schedule` should detect and remove all existing autopilot agents for the same project, regardless of account number.

**Tests:** `tests/test_launchd_install.bats` or existing schedule tests

- `--list` shows correct project, account, and status for installed agents
- Rescheduling with a different account removes the old agents
- `--list` with no agents installed shows a clear "no agents" message

## Task 150: Fix bin/ scripts breaking when invoked via symlinks

**Objective:**

All 6 scripts in `bin/` use `source "${BASH_SOURCE[0]%/*}/../lib/entry-common.sh"` to find the shared library. When invoked via symlinks (e.g. `~/.local/bin/autopilot-start` → `repo/bin/autopilot-start`), `BASH_SOURCE[0]` resolves to the symlink location, not the real file. This causes `lib/entry-common.sh: No such file or directory` on every manual CLI invocation after `make install`.

The launchd agents use full paths and are unaffected. All manual commands fail, including `autopilot-start .`, `autopilot-doctor .`, and `autopilot-status .`.

Resolve the symlink before computing the path to `lib/`. Use `readlink -f` on Linux. Use a portable equivalent on macOS, which lacks `readlink -f` without coreutils. Apply the fix to all 6 affected scripts (`autopilot-dispatch`, `autopilot-doctor`, `autopilot-live-test`, `autopilot-review`, `autopilot-start`, and `autopilot-status`).

**Tests:** `tests/test_install.bats` or new file

- Scripts work when invoked via symlink
- Scripts still work when invoked directly
- Symlink resolution works on macOS without GNU readlink

## Task 151: Use project name in launchd agent labels to prevent cross-project stomping

**Objective:**

Launchd agent labels currently use `com.autopilot.{role}.{account}` (e.g. `com.autopilot.dispatcher.1`). When two projects use the same account number, their agents have identical labels for the same role. Scheduling the second project overwrites the first project's plist file and replaces its agent without warning. Only one project can run per account.

Change the label format to include the project name: `com.autopilot.{project}.{role}.{account}` (e.g. `com.autopilot.mathviz.dispatcher.1`, `com.autopilot.ai-reviewer.dispatcher.2`). Derive the project name from the basename of the project directory.

This affects `autopilot-schedule` (label generation, install, uninstall, `--list`), the doctor's scheduler check (matching labels to projects), and any code that parses or matches launchd labels. The `self` prefix used for the autopilot project itself should also follow the new convention.

Migration: When `autopilot-schedule` runs, detect and remove agents with old-format labels (`com.autopilot.{role}.{account}`) for the same project before installing agents with new-format labels.

**Tests:** `tests/test_launchd_install.bats`

- Two projects on the same account get distinct labels
- Scheduling project B does not remove project A's agents
- Rescheduling removes old-format labels
- `--uninstall` removes only the target project's agents

## Task 152: Fixer should fall back to cold start when session resume fails

**Objective:**

The fixer agent uses `--resume` to retain the context of the coder's Claude session. The session ID may no longer exist if the account changed mid-task, the session expired, or the config directory changed. In that case, Claude exits immediately with `No conversation found with session ID: ...`, exit code 1, and zero output. The fixer counts each failure as a retry and repeats the attempt until the Phase B reset.

When `run_claude` fails with `--resume` and produces zero output, check stderr for "No conversation found". If stderr contains that message, log a warning and discard the stale session ID. Retry immediately with a cold start and the system prompt in the same fixer invocation. Do not increment the retry count for a session lookup failure.

**Suggested Path:**

In `lib/fixer.sh`, after `_run_agent_with_hooks` returns with a failure, check if the output file is empty/zero-bytes and stderr contains "No conversation found". If so, rebuild `extra_args` without `--resume` (add `--system-prompt` instead) and re-run. Log the fallback clearly: `"Session ${session_id} not found — falling back to cold start"`.

Also delete the stale coder/fixer JSON that contained the bad session ID so subsequent fixer iterations don't hit the same problem.

**Tests:** `tests/test_fixer.bats`

- The fixer falls back to a cold start when it cannot find the session to resume
- The fixer deletes the stale session JSON after the fallback
- The fixer does not increment the retry count when it cannot find the session

## Task 153: Fix autopilot-init to create hard pause

**Objective:**

`autopilot-init` creates an empty PAUSE file via `touch .autopilot/PAUSE` (line 422 of `bin/autopilot-init`). An empty file is a soft pause, which does not prevent the dispatcher from entering a tick. This means installing launchd agents during init immediately starts the pipeline before the user runs `autopilot-start`.

Change `autopilot-init` to write content to the PAUSE file so it acts as a hard pause.

**Suggested Path:**

In `bin/autopilot-init`, replace `touch ".autopilot/PAUSE"` with:
```bash
echo "Paused by autopilot-init. Run autopilot-start to begin." > ".autopilot/PAUSE"
```

Update the existing test `"init: creates .autopilot/PAUSE file"` to verify that the file contains data and therefore signals a hard pause.

**Tests:** `tests/test_init.bats`

- Init creates a non-empty PAUSE file
- PAUSE file content is treated as hard pause by `check_quick_guards` (returns 1)

## Task 154: Fix soft pause to prevent task advancement after merge

**Objective:**

`_handle_merged` in `lib/dispatch-helpers.sh` calls `_finalize_merged_task` which calls `_advance_task` without ever checking for soft pause. A soft-paused pipeline that merges a task immediately advances to the next task and starts a new coder on the next tick, defeating the purpose of soft pause ("finish current work, then stop").

Add a `check_soft_pause` call so the pipeline stops between tasks when soft-paused.

**Suggested Path:**

In `lib/dispatch-helpers.sh`, add `check_soft_pause "$project_dir"` at the end of `_handle_merged()`, after `_finalize_merged_task` returns. The pipeline finishes recording metrics, generating the summary, and cleaning up the worktree for the merged task before the soft pause prevents the next task from starting.

**Tests:** `tests/test_soft_pause.bats`

- Soft pause after merge: `_handle_merged` calls `check_soft_pause`
- The pipeline advances to the next task and sets its status to `pending`, but the tick exits before `_handle_pending` runs
- A hard pause still blocks the dispatcher at tick entry

## Task 155: Fix soft pause flag to survive across ticks

**Objective:**

The soft pause mechanism sets `_AUTOPILOT_SOFT_PAUSE=1` as a process-local environment variable in `check_quick_guards`, then `check_soft_pause` checks that variable later. But each launchd tick is a new process — the flag dies when the tick exits. The next tick sets it again, does one phase of work, exits, and the cycle repeats indefinitely. Soft pause effectively does nothing.

Fix `check_soft_pause` to re-read the PAUSE file from disk instead of relying on a process-local flag.

**Suggested Path:**

Replace the flag-based check in `check_soft_pause` (in `lib/entry-common.sh`) with a direct filesystem check:

```bash
check_soft_pause() {
  local project_dir="$1"
  local pause_file="${project_dir}/.autopilot/PAUSE"
  if [[ -f "$pause_file" ]]; then
    local content
    content="$(cat "$pause_file" 2>/dev/null | tr -d '[:space:]')"
    if [[ -z "$content" ]]; then
      log_msg "$project_dir" "INFO" \
        "Soft pause — stopping after phase completion"
      exit 0
    fi
  fi
}
```

This way, soft pause is checked from disk at every phase boundary regardless of which process is running. The `_AUTOPILOT_SOFT_PAUSE` flag and its export in `check_quick_guards` can be removed as dead code.

**Tests:** `tests/test_soft_pause.bats`

- `check_soft_pause` exits when the soft pause file exists on disk, even without the environment flag
- Removing the PAUSE file between ticks allows the next tick to proceed
- `check_soft_pause` is a no-op when no PAUSE file exists
- In two simulated ticks with an empty PAUSE file, the soft pause blocks both ticks at the phase boundary

## Task 156: Merger should retry merge instead of resetting to pending

**Objective:**

When `squash_merge_pr` fails (exit=2), `_handle_merger_result` calls `_retry_or_diagnose`, which resets the task all the way back to `pending` — spawning a full coder re-run. But a merge failure doesn't mean the code is wrong. The merger already approved it, tests pass. The failure is an operational issue (GitHub API race, transient error, mergeability not computed yet). Resetting to `pending` wastes a full coder cycle and can make things worse by deleting the branch and closing the PR.

Add a dedicated merge retry path that retries the merge operation itself (with a short delay for GitHub to compute mergeability) before falling back to the general retry logic.

**Suggested Path:**

In `lib/merger.sh`, modify `squash_merge_pr` to check the PR's mergeable status before attempting merge. If status is `UNKNOWN`, wait up to 30 seconds (polling every 5s) for GitHub to compute it. If `CONFLICTING`, attempt auto-rebase first.

In `lib/dispatch-handlers.sh`, modify the `MERGER_ERROR` case in `_handle_merger_result` to:
1. Check whether the PR is still open. If it is closed, reopen it with `gh pr reopen`
2. Retry the merge up to 3 times (with 5s delay between attempts) before calling `_retry_or_diagnose`
3. Call `_retry_or_diagnose` only if all merge retries fail

Add a `merge_retry_count` to state.json, similar to `fixer_retry_count`.

**Tests:** `tests/test_merger.bats`

- Merge retry succeeds on second attempt without resetting to pending
- The merger calls `_retry_or_diagnose` after all merge retries fail
- The merger reopens a closed PR before retrying the merge
- When the mergeable status is UNKNOWN, the merger polls for an updated status before attempting the merge

## Task 157: Check PR state before attempting squash merge

**Objective:**

`squash_merge_pr` calls `gh pr merge --squash` without first checking if the PR is open. If the PR was closed (e.g., by GitHub auto-closing when the head ref was deleted during a retry), the merge always fails with exit 2. The pipeline retries the merge against a closed PR until retries are exhausted, wasting all retry budget on an impossible operation.

Check the PR state before merging and reopen the PR if it is closed.

**Suggested Path:**

In `lib/merger.sh`, add a pre-merge check in `squash_merge_pr`:

```bash
local pr_state
pr_state="$(timeout "$timeout_gh" gh pr view "$pr_number" \
  --repo "$repo" --json state --jq '.state' 2>/dev/null)" || true

if [[ "$pr_state" == "CLOSED" ]]; then
  log_msg "$project_dir" "WARNING" \
    "PR #${pr_number} is closed — attempting reopen"
  timeout "$timeout_gh" gh pr reopen "$pr_number" \
    --repo "$repo" 2>/dev/null || {
    log_msg "$project_dir" "ERROR" \
      "Failed to reopen PR #${pr_number}"
    return 1
  }
  # Wait for GitHub to process the reopen
  sleep 3
fi
```

Also add a mergeability poll: if `mergeable` is `UNKNOWN`, poll up to 30s before proceeding. The current code logs "Unknown mergeable status — proceeding" in `resolve_pre_merge_conflicts` which is too optimistic.

**Tests:** `tests/test_merger.bats`

- The merger reopens a closed PR before attempting the merge
- If the merger cannot reopen the PR, it returns an error without attempting the merge
- When mergeability is UNKNOWN, the merger polls with a timeout

## Task 158: Prevent branch deletion from closing the PR during retries

**Objective:**

When `_retry_or_diagnose` resets a task to `pending` from the `merging` state, the next `_handle_pending` call may delete the task branch (Phase B reset at retry 3+). Deleting the head ref causes GitHub to auto-close the associated PR. Subsequent merge attempts then fail because the PR is closed.

During a retry, the pipeline should preserve any branch with an open PR. If the pipeline must recreate the branch, it should reopen the PR afterward.

**Suggested Path:**

In `_handle_branch_reset` (lib/dispatch-handlers.sh), check whether the branch has an open PR before deleting it. If it does, choose one of these options:
- Reset the branch to the target ref without deleting it (`git reset --hard origin/main`), or
- After recreating the branch and force-pushing, reopen the PR with `gh pr reopen`

The simpler approach: when retrying from `merging` state specifically, don't go all the way back to `pending`. Instead, add a dedicated merge-retry path that stays in the `merging`/`fixed` area without touching the branch.

**Tests:** `tests/test_dispatcher_pending.bats`

- A Phase B reset preserves a branch with an open PR
- The pipeline reopens the PR if it recreates the branch
- On the first merge failure, a retry from merging does not reset the task to pending

## Task 159: Log stderr from gh commands instead of swallowing it

**Objective:**

`squash_merge_pr` in `lib/merger.sh` (line 231) runs `gh pr merge ... 2>/dev/null`, throwing away the actual error message from GitHub. This makes merge failures impossible to diagnose — the log just says "Failed to squash-merge" with no reason. The same pattern (`2>/dev/null` on `gh` and `git` calls) appears in several other places: `check_pr_mergeable`, `rebase_task_branch`, and `squash_merge_pr`.

Capture stderr from `gh` and `git` commands and log it on failure instead of discarding it.

**Suggested Path:**

In `squash_merge_pr`, store stderr in a variable and log it if the command fails:

```bash
local merge_stderr
merge_stderr="$(timeout "$timeout_gh" gh pr merge "$pr_number" \
  --squash --delete-branch \
  --repo "$repo" 2>&1 1>/dev/null)" || {
  log_msg "$project_dir" "ERROR" \
    "Failed to squash-merge PR #${pr_number}: ${merge_stderr}"
  return 1
}
```

Apply the same pattern to `check_pr_mergeable` (line 43), `rebase_task_branch` (lines 104, 114), and any other `gh` or `git` call that uses `2>/dev/null` and then logs a generic error on failure. Leave `2>/dev/null` in place for calls that intentionally ignore errors (like `launchctl bootout` in schedule scripts or optional cleanup commands).

**Tests:** `tests/test_merger.bats`

- Failed squash merge logs the stderr from `gh pr merge`
- Failed mergeable check logs the stderr from `gh pr view`

---

## Task 160: Include task description in reviewer prompts

**Objective:**

The reviewers currently only receive the PR diff with the prompt "Review the
following PR diff." They have no context about what the task was supposed to
accomplish, so they cannot detect missing features — only code quality issues
within what was implemented. This caused a real miss: PR #45 in the mathviz
project was supposed to add HTML UI elements for resolution controls, but
only the backend was implemented. No reviewer caught it because none of them
knew what the task required.

Pass the task description from `tasks.md` to each reviewer so they can verify
that the diff actually implements what the task specifies. This enables
reviewers to flag missing work, not just bugs in existing work.

**Suggested Path:**

1. In `_execute_review_cycle()` in `review-runner.sh`, extract the task
   description the same way the merger does (lines 757-763 of
   `dispatch-handlers.sh`):
   ```bash
   local task_number
   task_number="$(read_state "$project_dir" "current_task")"
   local tasks_file
   tasks_file="$(detect_tasks_file "$project_dir")" || true
   local task_description=""
   if [[ -n "$tasks_file" ]] && [[ -n "$task_number" ]]; then
     task_description="$(extract_task "$tasks_file" "$task_number")" || true
   fi
   ```

2. Pass `task_description` to `run_reviewers()` in `reviewer.sh`,
   which passes it to `_run_single_reviewer()`.

3. In `_run_single_reviewer()`, prepend the task description to the diff
   file or include it in the prompt so each reviewer can compare the
   requirements with the implementation:
   ```
   ## Task Description
   <task body from tasks.md>
   ---
   ## PR Diff
   <diff>
   ```

4. In standalone mode (`--pr N`), `state.json` may omit the task number.
   If the number is missing, omit the task description. The reviewer
   prompt should work with or without the description.

5. Update the reviewer persona prompts, especially `general.md` and
   `design.md`. When a task description is available, the prompts should
   instruct reviewers to check the diff against the requirements and flag
   missing features or incomplete implementations.

**Tests:** `tests/test_reviewer.bats`

- The reviewer prompt includes the task description when it is available in state
- In standalone mode, the reviewer prompt works without a task description
- Task description is extracted from tasks.md using current_task from state
- Each reviewer persona receives the task description in its input

## Task 161: Auto-heal missing `--dangerously-skip-permissions` in non-interactive mode Auto-heal missing `--dangerously-skip-permissions` in non-interactive mode

When preflight detects non-interactive mode (no TTY) but `AUTOPILOT_CLAUDE_FLAGS`
does not contain `--dangerously-skip-permissions`, the pipeline logs CRITICAL and
fails — every 10 seconds, forever. This creates an infinite error loop if
`autopilot.conf` is accidentally deleted by a git operation or missing from a
new project that was started without `autopilot-init`.

**Fix:** In non-interactive mode, preflight should add
`--dangerously-skip-permissions` to `AUTOPILOT_CLAUDE_FLAGS` if the flag is
missing. Change the value in memory only. Do not write it to disk.
Log an INFO or WARNING message that preflight added the flag automatically.
Unattended dispatch requires this flag because a non-interactive dispatch
must never wait for a response to a permission prompt.

**Implementation:**

1. In `lib/preflight.sh`, find the check that validates `AUTOPILOT_CLAUDE_FLAGS`.
2. Instead of logging CRITICAL and returning failure, append
   `--dangerously-skip-permissions` to `AUTOPILOT_CLAUDE_FLAGS` in the current
   shell environment.
3. Log: `[WARN] Non-interactive mode: auto-injected --dangerously-skip-permissions
   into CLAUDE_FLAGS (set explicitly in autopilot.conf to suppress this warning)`
4. Continue preflight without returning a failure.

**Tests:** `tests/test_preflight.bats`

- In non-interactive mode, preflight adds the flag and passes if the config omits it
- In non-interactive mode, preflight neither logs a warning nor adds the flag again if it is already set
- Interactive mode without flag: no injection (interactive mode doesn't need it)

## Task 162: Color-coded doctor output and streaming in `autopilot start`

Two UX issues with `autopilot-doctor` and `autopilot-start`:

### Issue 1: Doctor output has no color

`[PASS]`, `[FAIL]`, and `[WARN]` brackets in `autopilot-doctor` are plain text.
They should use ANSI colors when outputting to a terminal (TTY):
- `[PASS]` → green (`\033[32m`)
- `[FAIL]` → red (`\033[31m`)
- `[WARN]` → yellow (`\033[33m`)

Use color only when stdout is a TTY (`[[ -t 1 ]]`). If stdout is piped or
captured, emit plain text without escape codes.

**Implementation:**

1. In `bin/autopilot-doctor`, add a color detection block near the top:
   ```bash
   if [[ -t 1 ]]; then
     _GREEN=$'\033[32m' _RED=$'\033[31m' _YELLOW=$'\033[33m' _RESET=$'\033[0m'
   else
     _GREEN="" _RED="" _YELLOW="" _RESET=""
   fi
   ```

2. Update `_pass()`, `_fail()`, and `_warn()` (lines 95-101):
   ```bash
   _pass() { echo "${_GREEN}[PASS]${_RESET} $1"; }
   _fail() { echo "${_RED}[FAIL]${_RESET} $1"; _DOCTOR_FAILURES=$(( _DOCTOR_FAILURES + 1 )); }
   _warn() { echo "${_YELLOW}[WARN]${_RESET} $1"; }
   ```

3. Also colorize the final summary line:
   - "All checks passed." → green
   - "N check(s) failed." → red

### Issue 2: `autopilot start` buffers all doctor output

`bin/autopilot-start` line 88 captures doctor output into a variable:
```bash
DOCTOR_OUTPUT="$("$DOCTOR_CMD" "$PROJECT_DIR" 2>&1)" || DOCTOR_STATUS=$?
```

Users see no output for 5-10 seconds while doctor runs.
Show each check's result as soon as the check finishes.

**Fix:** Run doctor directly (not captured), using `tee` or a temp file to
preserve the output for the scheduler-failure grep on line 94:

```bash
DOCTOR_TMPFILE="$(mktemp)"
trap 'rm -f "$DOCTOR_TMPFILE"' EXIT
DOCTOR_STATUS=0
"$DOCTOR_CMD" "$PROJECT_DIR" 2>&1 | tee "$DOCTOR_TMPFILE" || DOCTOR_STATUS=${PIPESTATUS[0]}

if [[ "$DOCTOR_STATUS" -ne 0 ]]; then
  echo ""
  if grep -qF '[FAIL] No scheduler found' "$DOCTOR_TMPFILE"; then
    _offer_scheduler_install
  fi
  echo "Start aborted — fix the issues above and try again."
  exit 1
fi
```

Users see each result as doctor prints it, and the scheduler check can
still read the saved output.

**Tests:** `tests/test_doctor.bats`

- PASS lines include green ANSI codes when stdout is a TTY
- FAIL lines include red ANSI codes when stdout is a TTY
- Output contains no ANSI codes when stdout is not a TTY (for example, when piped)
- WARN lines include yellow ANSI codes when stdout is a TTY

**Tests:** `tests/test_start.bats` (or wherever start is tested)

- `autopilot start` streams doctor output without buffering it
- Scheduler failure detection still works with tee-based capture

## Task 163: Handle oversized diffs with a diff-reduction reviewer instead of failing

**Problem:**

When a PR diff exceeds `AUTOPILOT_MAX_DIFF_BYTES` (default 500KB), the reviewer
returns exit code 2 and `_transition_on_error` keeps the pipeline in `pr_open`.
Each subsequent tick retries the review with the same oversized diff.
When `reviewer_retry_count` reaches 6, the pipeline pauses.
The retries cannot succeed because the diff size never changes.

A coder renamed 166 files instead of deleting 29 duplicates. The resulting
643KB diff permanently blocked the pipeline.

**Solution:**

For an oversized diff, run a **diff-reduction reviewer** that analyzes the diff
and posts review comments suggesting how to reduce its size. The fixer then
addresses those suggestions. If the diff drops below the limit, the normal
5-reviewer process runs.

### New state flow for oversized diffs

```
pr_open → diff too large → spawn diff-reduction reviewer → post comments
        → transition to "reviewed" (same as normal review)
        → fixer addresses comments → transition to "fixed"
        → re-check diff size:
            - If now under limit → transition to "pr_open" for normal review
            - If still over limit → retry diff-reduction (up to max retries)
```

### 1. Add diff-reduction reviewer prompt

Create `reviewers/diff-reduction.md`:

```markdown
You are reviewing a pull request whose diff is too large for the normal review
pipeline. Your job is to suggest concrete changes that will reduce the diff size
so that the regular code reviewers can process it.

## Common causes of oversized diffs

1. **File renames/renumbering** — The coder deleted files then renumbered the
   remaining files to close gaps. Git sees this as N deletions + N additions
   instead of simple deletes. Fix: revert the renames, keep original filenames,
   leave gaps in numbering.

2. **Large generated/content files added** — A big file was added that could be
   generated at build time, split into smaller pieces, or doesn't belong in the
   repo.

3. **Unnecessary reformatting** — The coder reformatted files beyond what the
   task required, inflating the diff with whitespace/style changes.

4. **Copying instead of moving** — Code was duplicated rather than extracted,
   resulting in the same content appearing twice in the diff.

## What you receive

- A list of all changed files with their diff sizes
- Sampled portions of the diff (the full diff is too large to include)
- The task description (what the coder was supposed to implement)

## Instructions

- Identify which files are contributing most to the diff size
- Suggest specific, actionable changes to reduce the diff
- Focus on changes that preserve correctness while shrinking the diff
- Be specific: name the files, explain what to revert or restructure

## Output Format

List your suggestions as numbered items. Be concrete — the fixer agent will
execute these suggestions literally.

If you cannot identify ways to reduce the diff, respond with:
NO_REDUCTION_POSSIBLE
```

### 2. Modify `fetch_pr_diff` in `lib/reviewer.sh`

When the diff exceeds `max_diff_bytes`, build a **sampled diff file** instead of
returning exit code 2. Include the following:

1. A header stating the diff is oversized (`Total diff: 643KB, limit: 500KB`)
2. The full `--stat` output (file list with line counts — this is small)
3. The first ~200KB of the actual diff content (enough for the reviewer to
   see patterns)

Return the sampled diff file with a **new exit code 3**. Exit code 2 still
indicates a hard failure.

```bash
if [[ "$diff_bytes" -gt "$max_diff_bytes" ]]; then
  log_msg "$project_dir" "WARNING" \
    "PR #${pr_number} diff too large (${diff_bytes} bytes > ${max_diff_bytes} max)"

  # Build sampled diff for diff-reduction reviewer.
  local sampled_diff_file
  sampled_diff_file="$(mktemp "${TMPDIR:-/tmp}/autopilot-sampled-diff.XXXXXX")"
  _build_diff_header "$pr_number" "$branch_name" "$repo" > "$sampled_diff_file"
  printf '\n## OVERSIZED DIFF\n\n' >> "$sampled_diff_file"
  printf 'Total diff size: %s bytes (limit: %s bytes)\n\n' \
    "$diff_bytes" "$max_diff_bytes" >> "$sampled_diff_file"
  printf '### Changed files (--stat):\n```\n' >> "$sampled_diff_file"
  timeout "$timeout_gh" gh pr diff "$pr_number" --repo "$repo" \
    -- --stat 2>/dev/null >> "$sampled_diff_file" || true
  printf '```\n\n### Sampled diff (first ~200KB):\n```diff\n' >> "$sampled_diff_file"
  printf '%s' "$raw_diff" | head -c 200000 >> "$sampled_diff_file"
  printf '\n```\n' >> "$sampled_diff_file"

  echo "$sampled_diff_file"
  return 3
fi
```

### 3. Handle exit code 3 in `_execute_review_cycle` in `lib/review-runner.sh`

When `fetch_pr_diff` returns exit code 3, run only the `diff-reduction`
reviewer (not the normal 5 reviewers):

```bash
diff_file="$(fetch_pr_diff "$project_dir" "$pr_number")" || {
  local exit_code=$?
  if [[ "$exit_code" -eq 3 ]]; then
    # Oversized diff — run diff-reduction reviewer only.
    diff_file="$(fetch_pr_diff_result)"  # get the sampled diff path
    log_msg "$project_dir" "INFO" \
      "Review: diff oversized for PR #${pr_number} — running diff-reduction reviewer"
    _run_diff_reduction_review "$project_dir" "$pr_number" "$diff_file" "$mode"
    return $?
  elif [[ "$exit_code" -eq 2 ]]; then
    # ... existing hard-fail handling ...
  fi
}
```

The `_run_diff_reduction_review` function:
- Runs a single Claude reviewer with the `diff-reduction.md` persona prompt
- Gives the reviewer the sampled diff and task description
- Posts suggestions as PR review comments, as the normal reviewers do
- Transitions to `reviewed` state (so the fixer picks it up)

### 4. After fixer runs, re-check diff size

When the dispatcher leaves `fixed`, fetch the diff size again. If the diff is
under the limit, transition to `pr_open` so the normal 5-reviewer cycle runs.
If the diff still exceeds the limit, increment the retry count and repeat the
diff-reduction cycle.

Add the config option `AUTOPILOT_MAX_DIFF_REDUCTION_RETRIES` (default 2) to
limit how many times the pipeline repeats the diff-reduction cycle before pausing.

**Files:**

- `reviewers/diff-reduction.md` — new reviewer prompt
- `lib/reviewer.sh` — modify `fetch_pr_diff` to build a sampled diff when it returns exit code 3
- `lib/review-runner.sh` — handle exit code 3 and add `_run_diff_reduction_review`
- `lib/dispatcher.sh` — check the diff size again after `fixed` and before normal review
- `lib/config.sh` — add `AUTOPILOT_MAX_DIFF_REDUCTION_RETRIES` default

**Tests:** `tests/test_reviewer.bats`

- Diff under limit: returns exit 0 with full diff file (unchanged behavior)
- Diff over limit: returns exit 3 with sampled diff file
- The sampled diff contains the --stat output and the first ~200KB of the diff
- Sampled diff header includes size information

**Tests:** `tests/test_review_runner.bats`

- Exit code 3 triggers diff-reduction reviewer (not normal reviewers)
- The pipeline posts the diff-reduction review comments on the PR
- The pipeline transitions to `reviewed` after the diff-reduction review
- Exit code 2 still triggers the existing error handling

**Tests:** `tests/test_dispatcher.bats`

- If the fixer reduces an oversized diff below the limit, the pipeline transitions to `pr_open`
- If the diff still exceeds the limit after the fixer runs, the pipeline retries diff reduction
- The pipeline pauses when the number of diff-reduction retries exceeds the maximum

## Task 164: Recover from closed/deleted PRs instead of getting stuck

**Problem:**

When a PR gets closed (manually, by GitHub auto-close on branch deletion, or during failed retry cycles), the pipeline doesn't detect it and continues operating on the dead PR. This causes a cascade of wasted work and eventually a stuck pipeline.

**Real-world failure (culture repo, task 73):**

1. Task 73 used 5 retries because Claude returned 529 errors when the API was overloaded. The pipeline diagnosed the failure and re-queued the task.
2. PR #76 was closed at 20:55 during the failed retries.
3. On the successful retry (21:56), the coder finished and the pipeline found "Existing PR found for task 73 — skipping push/create" — but didn't check that PR #76 was **CLOSED**.
4. The tests, 5 reviewers ($2+), and a fixer ran needlessly against the closed PR.
5. The fixer crashed, likely because it could not push to the closed PR's branch. The crash stopped the dispatcher process.
6. Final state: `pr_open` pointing at closed PR #76, dispatcher dead, pipeline permanently stuck.

**Root cause:** `_ensure_pr_open()` exists and can reopen closed PRs, but it's only called during crash recovery and merge retries. It is NOT called at two critical points:
- When the coder finishes and finds an "existing PR" (line ~388 in dispatch-handlers.sh)
- When the pipeline transitions to `pr_open`

**Fix:**

### 1. Validate PR state after coder completes

In `_handle_implementing_result()`, after finding an existing PR (`pr_url` is non-empty), call `_ensure_pr_open()` to verify the PR is still open. If the PR is CLOSED, attempt to reopen it. If reopen fails, create a new PR instead of proceeding with the closed one.

```
# After "Existing PR found" log message:
if ! _ensure_pr_open "$project_dir" "$pr_number"; then
  # PR is merged — skip to merged state
  update_status "$project_dir" "merged"
  return
fi
# _ensure_pr_open reopens CLOSED PRs automatically
```

### 2. Add PR state check at `pr_open` entry

In `_handle_pr_open()`, before checking the test gate result, verify the PR is still open. If the PR was closed externally (e.g., by a human or by GitHub), detect it early rather than letting reviews and fixers run against a dead PR.

```bash
local pr_number
pr_number="$(read_state "$project_dir" "pr_number")"
if [[ -n "$pr_number" && "$pr_number" != "0" ]]; then
  _ensure_pr_open "$project_dir" "$pr_number" || {
    # PR already merged externally — advance to merged
    update_status "$project_dir" "merged"
    return 0
  }
fi
```

### 3. Add PR state check before spawning fixer

During the `reviewed → fixing` transition, verify that the PR is open before starting the fixer agent. The fixer must push commits to the PR branch and will fail if the PR is closed.

### 4. Handle reopen failure gracefully

If `_ensure_pr_open()` cannot reopen a closed PR, for example because the branch was deleted, the pipeline should:
- Log an ERROR with context
- Create a new PR from the existing branch if the branch still exists
- Reset to `pending` and retry the task from the start if the branch is gone too

Currently `_ensure_pr_open` silently continues after a failed reopen — it should return a distinct exit code so callers can handle the failure.

### 5. Improve `_ensure_pr_open()` return codes

Current behavior: returns 0 for open/closed (even if reopen fails), returns 1 only for MERGED. Change to:
- Return 0: PR is open (was already open, or successfully reopened)
- Return 1 if the PR is merged
- Return 2: PR is closed and reopen failed

This lets callers distinguish "PR is usable" from "PR is dead."

**Tests:** `tests/test_dispatch_handlers.bats`

- When the coder finishes and the existing PR is closed, the pipeline reopens the PR before proceeding
- When the coder finishes and the existing PR is merged, the pipeline transitions to the merged state
- `_handle_pr_open` detects and reopens a PR that was closed externally
- The pipeline does not start the fixer if it cannot reopen a closed PR
- `_ensure_pr_open` returns distinct codes for open/merged/reopen-failed
- Pipeline creates new PR when reopen fails but branch still exists
- The pipeline resets to pending when both the PR and the branch are gone

## Task 165: Auto-convert draft PRs to ready instead of looping on merge failures

**Objective:**

When `mark_pr_ready` fails after the coder creates a draft PR, the pipeline should detect and recover from the draft state rather than burning retries. Currently, a failed `mark_pr_ready` is logged as a warning and the pipeline proceeds — but when the merger tries to squash-merge, GitHub rejects it with "Pull Request is still a draft." The merge retry loop retries the same merge without fixing the cause, exhausting all merge retries, then falling through to the main retry budget. This wastes the full retry budget on a single fixable error. In one observed case, this produced 43 failed merge attempts and 10 wasted merger reviews over 80 minutes before the task was skipped entirely.

The pipeline should (1) detect "still a draft" merge errors and mark the PR as ready before retrying, (2) detect draft PRs during PR state checks and mark them as ready, (3) exclude draft-related merge failures from the main retry budget, and (4) retry the initial `mark_pr_ready` call if it fails.

**Suggested path:**

The merge retry logic should check the last error for draft-related messages and call `gh pr ready` before the next attempt. The existing `_ensure_pr_open` functions are natural places to also query `isDraft` alongside `state` and convert proactively. For the initial `mark_pr_ready` after coder completion, a single retry with a short delay is enough — if it still fails, log at ERROR level so it's visible. When merge retries are exhausted but the cause is "still a draft," reset the merge retry counter after converting rather than falling through to the main retry budget.

**Tests:** `tests/test_dispatch_handlers.bats` and `tests/test_merger.bats`

- If a merge fails with "still a draft", the pipeline marks the PR as ready before retrying
- The PR state check detects draft PRs and marks them as ready
- "Still a draft" merge failures don't increment the main retry counter
- If the initial `mark_pr_ready` call fails, the pipeline retries it once before proceeding
- If `gh pr ready` fails, the pipeline logs an ERROR and uses the main retry budget

## Task 166: Self-update autopilot installation from git

**Objective:**

Autopilot installations are git checkouts that never update themselves. When bug fixes are merged to `origin/main`, remote machines keep running the old code until someone manually SSHes in and pulls. This is especially painful because autopilot fixes its own bugs — a fix merged on one machine doesn't reach others. The pipeline should periodically fast-forward pull its own install directory so that bug fixes propagate automatically.

Allow only fast-forward updates. Never force a pull or create a merge commit. Skip the update if the installation directory has local changes. A failed pull must never block a dispatcher tick. Add the config variable `AUTOPILOT_SELF_UPDATE_INTERVAL` (default 300 seconds). Set it to 0 to disable updates.

**Suggested path:**

Store a Unix timestamp in a marker file and fetch only when the update interval has elapsed. Resolve the installation directory from `BASH_SOURCE`, as the entry points already do implicitly. Both the dispatcher and reviewer entry points should check for updates. They share the marker file to limit fetches to one per interval. Log the new commit on success and a warning on failure.

**Tests:** `tests/test_self_update.bats`

- Update runs when marker is missing or stale, skipped when fresh
- The pipeline skips the update when the installation directory has uncommitted changes
- The pipeline skips the update when the interval is 0
- If the pull fails, the pipeline logs a warning and continues the tick

## Task 167: Periodic cleanup of stale worktrees

**Objective:**

Worktrees accumulate in `.autopilot/worktrees/` when their owning process is killed before cleanup runs. Both task worktrees (`task-N`) and test worktrees (`test-NNNNN`) leak — the existing `cleanup_stale_worktrees` only handles `task-*` and ignores `test-*` entirely. The pipeline should periodically find and remove all worktrees older than a configurable max age (default 24 hours). "Age" is determined by the directory's modification time (`stat -f %m` on macOS).

Add config variables `AUTOPILOT_WORKTREE_CLEANUP_INTERVAL` (default 3600 seconds) and `AUTOPILOT_WORKTREE_MAX_AGE` (default 86400 seconds). After removing directories, run `git worktree prune` to remove stale worktree records from Git.

**Suggested path:**

Run cleanup early in the dispatcher tick. Use a marker file to limit how often cleanup runs, as the self-update check does in Task 166. Compare each directory's modification time under `.autopilot/worktrees/` with the current time. Remove directories older than the maximum age. Try `git worktree remove --force` first so Git updates its worktree records. If that fails for a broken worktree, use `rm -rf`.

**Tests:** `tests/test_worktree_cleanup.bats`

- Cleanup removes worktrees older than the maximum age and preserves younger ones
- Both `task-*` and `test-*` patterns are cleaned
- Cleanup skipped when marker is fresh, runs when missing or stale
- If `git worktree remove` fails, cleanup uses `rm -rf`

## Task 168: Post agent session summary comment on PR after merge

**Objective:**

After a PR merges, the pipeline should post one concise comment on the PR listing all Claude agent sessions that contributed to it. The comment lets anyone debugging a merged PR identify the exact coder, reviewer, fixer, and merger sessions. Each entry should include the agent role (coder, reviewer persona name, fixer, merger) and the session ID. Include the wall-clock duration when available.

`_save_agent_output()` already saves Claude's JSON output, including `session_id`, to `.autopilot/logs/{agent}-task-{N}.json`. Collect the session IDs at merge time and include them in a PR comment.

**Suggested path:**

After the merge succeeds, scan `.autopilot/logs/` for all `*-task-{N}.json` files. Extract `session_id` from each using `jq`. Format a markdown comment with a table or list of role + session ID + duration. Post it with `gh pr comment`. If any session file is missing or lacks a session ID, skip that entry rather than failing. This should not block or delay the merge — if the comment fails to post, log a warning and continue.

**Tests:** `tests/test_dispatch_handlers.bats`

- The pipeline posts the session summary after the merge succeeds
- The pipeline skips missing or malformed session files
- If posting the comment fails, the pipeline logs a warning and continues
- The comment includes all agent roles present in the session files (coder, reviewers, fixer, merger)

## Task 169: Fixer should cold-start by default instead of resuming the coder session

**Objective:**

The fixer currently resumes the coder's Claude session via `--resume`, inheriting the full conversation history. This is problematic: the coder's context window may be nearly exhausted, leaving the fixer little room to work. If the coder timed out or went down a wrong path, the fixer inherits that bad state. The fixer should instead always start a fresh session with a clean context window. To compensate for the lost context, the fixer's prompt should include the coder's commit messages from the PR branch as a "what was done" summary — this gives the fixer the *what* without the full conversation baggage.

Keep `--resume` available through the config flag `AUTOPILOT_FIXER_RESUME_SESSION` (default false). Subsequent fixer iterations should also start new sessions by default, even when the fixer revises its own work. The review comments and test output already provide enough context.

**Suggested path:**

The session resolution logic currently tries fixer output then coder output before falling back to cold start. Invert the default: skip session resolution unless the config flag is set. For the commit message context, gather the branch's commits since it diverged from main (something like `git log main..HEAD --format='%s%n%b'`) and include them as a new section in the fixer prompt alongside the existing review comments, diagnosis hints, and test output. Keep the commit summary concise — subject lines and bodies, not full diffs.

**Tests:** `tests/test_fixer.bats`

- By default, the fixer starts a new session even when the coder's session ID is available
- The fixer prompt includes commit messages from the PR branch
- Setting `AUTOPILOT_FIXER_RESUME_SESSION=true` restores resume behavior
- Empty commit log (no commits on branch) doesn't break the prompt

## Task 170: Fixer failure should retry from pr_open, not restart the full pipeline

**Objective:**

When the fixer fails and `_retry_or_diagnose` is called from the `fixing` state, the pipeline resets to `pending`, which re-runs the coder, pushes new commits, and triggers a full re-review cycle. This wastes the entire review budget on code that was already reviewed. It has happened 16 times historically, wasting ~80 reviewer invocations. Task 147 fixed this for fixer *crashes* (process dies mid-run), but not for fixer *failures* (empty output, test retries exhausted, fixer retries exhausted). The `_retry_or_diagnose` function already has a special case for `merging` state (goes to `fixed`); the `fixing` state needs the same treatment — it should go to `pr_open` so the existing code gets re-reviewed on the current SHA and re-fixed, rather than starting over from scratch.

**Suggested path:**

Add a `fixing` case to `_retry_or_diagnose` in `lib/dispatch-helpers.sh`, similar to the existing `merging` case. Transitioning to `pr_open` is the right target because it lets the reviewer see whatever the fixer changed (if anything) and the fixer gets fresh review feedback. The reviewed SHA dedup in `reviewer-posting.sh` will automatically skip reviewers if the SHA hasn't changed, so no extra cost when the fixer produced no commits. Make sure `test_fixing` (the other state that calls this function from the fixer path) gets the same treatment.

**Tests:** `tests/test_dispatch_helpers.bats`

- `_retry_or_diagnose` transitions from `fixing` to `pr_open` instead of `pending`
- `_retry_or_diagnose` also transitions from `test_fixing` to `pr_open`
- `_retry_or_diagnose` still transitions from `merging` to `fixed`
- `_retry_or_diagnose` still transitions from `implementing` to `pending`

## Task 171: Fixer timeout comment should not show contradictory test results

**Objective:**

When the fixer times out with no output, `_handle_fixer_result` in `lib/dispatch-handlers.sh` calls `post_fixer_result_comment` with `is_tests_passed="false"` because it skips postfix verification entirely. However, `_build_fixer_result_comment` in `lib/pr-comments.sh` still reads test output from `test_gate_output.log` (written by the background test gate, not postfix) and parses a test summary from it. This creates a contradictory comment: the header says "❌ Failed" but the test output section shows all tests passing. Users see "❌ Failed" followed by "1172 passed, 0 failed" and are confused. The comment should accurately reflect what happened — the fixer timed out without producing changes, and no postfix tests were run.

**Suggested path:**

When `_handle_fixer_result` detects that the fixer produced no output (`fixer_pushed=false && fixer_exit != 0`), it should pass a flag to `post_fixer_result_comment` indicating that postfix was skipped, clear stale test gate artifacts, or skip reading them. The simplest fix is to omit `artifact_dir` or pass an empty or nonexistent path when postfix was skipped. Then `_build_fixer_result_comment` cannot find stale test output. Alternatively, replace "❌ Failed" with "Fixer timed out — no postfix tests run". The comment must show only test results from the current postfix run.

**Tests:** `tests/test_pr_comments.bats`

- The fixer timeout comment shows a timeout message instead of "❌ Failed" with passing test output
- Fixer timeout comment does not include stale test gate output
- Normal fixer result comment still includes actual postfix test output when postfix ran
- Fixer no-output with non-timeout exit code still reports failure accurately

## Task 172: Fixer failure retry should go to fixed (merger), not pr_open (reviews)

**Objective:**

Task 170 changed `_retry_or_diagnose` to route fixer failures from `fixing` to `pr_open` instead of `pending`. This avoids restarting the full coder cycle, but `pr_open` still triggers all 5 reviewer invocations on the new SHA. Reviews should only happen once — on the initial PR. After the fixer pushes changes, the pipeline should go straight to the merge path to verify tests and merge, not re-review. The correct target is `fixed`, which enters the merge handler where postfix tests are run. If tests pass, the PR merges. If tests fail, the existing retry logic handles it.

**Suggested path:**

In `_retry_or_diagnose` in `lib/dispatch-helpers.sh`, change the target for the `fixing` case added by task 170 from `pr_open` to `fixed`. Make the same change for `test_fixing`. The `fixed` state handler already runs postfix tests and proceeds to merge if they pass. Add `test_fixing:fixed` to `_VALID_TRANSITIONS` in `lib/state.sh` if the transition is missing. Changing the routing target takes one line.

**Tests:** `tests/test_dispatch_helpers.bats`

- `_retry_or_diagnose` transitions from `fixing` to `fixed` instead of `pr_open` or `pending`
- `_retry_or_diagnose` transitions from `test_fixing` to `fixed`
- The full pipeline does not invoke reviewers after a fixer failure
- `_retry_or_diagnose` still transitions from `merging` to `fixed`

## Task 173: Merger rejection loop — fixer commits not persisting across iterations

**Objective:**

When the merger rejects a PR, the pipeline transitions to `reviewed` → `fixing`, and the fixer runs again. The fixer claims to fix issues and push commits, but the merger keeps seeing the original unfixed code. In practice (observed on novel-deconstructor PR #1), the fixer ran 5 times, the merger rejected 4 times saying "all issues remain," and only the final fixer iteration's commit landed on the remote. The root cause appears to be that the fixer's stop hook push command (`git push --no-verify 2>/dev/null || true` in `lib/hooks.sh:159`) silently swallows push failures. If a push fails for any reason (non-fast-forward, network error, auth issue), the `|| true` eats the error and the fixer's local commits never reach the remote. The merger then reviews the stale remote diff and rejects.

The fix should make push failures visible — either by logging them, retrying, or failing the fixer run so the pipeline can take corrective action. Additionally, the `verify_fixer_push` check in `_handle_fixer_result` should be the authoritative gate: if the SHA didn't change on the remote, the fixer should be treated as having produced no output regardless of what the stop hook reported.

**Suggested path:**

Change the push hook in `_build_push_command` to capture and log push stderr instead of discarding it with `2>/dev/null || true`. If push fails, write the error to a known location (e.g., `.autopilot/push_error.log`) so the pipeline can detect it. In `_handle_fixer_result`, if `verify_fixer_push` returns false (SHA unchanged), treat this the same as fixer-no-output regardless of exit code — don't run postfix on stale code. Consider adding a post-fixer explicit push step in `_handle_fixer_result` (from the worktree) as a fallback if the stop hook push failed.

**Tests:** `tests/test_hooks.bats`, `tests/test_dispatch_handlers.bats`

- Push hook failure is logged, not silently swallowed
- When verify_fixer_push returns false, the pipeline treats the fixer as having produced no output even if the fixer exit code is 0
- Postfix tests do not run when the remote SHA is unchanged
- The push retry succeeds when the initial hook push fails

## Task 174: autopilot-init should always create project CLAUDE.md even when global exists

**Objective:**

`scaffold_claude_md()` in `bin/autopilot-init` (lines 282-287) checks if `~/.claude/CLAUDE.md` exists and has more than 10 lines. If it does, it skips creating a project-level `CLAUDE.md` entirely. But the dispatcher's preflight check requires `CLAUDE.md` in the project directory, not globally. So `autopilot-init` says "global CLAUDE.md found — skipping" and then the dispatcher fails preflight. The global CLAUDE.md provides general engineering standards, but the project still needs its own CLAUDE.md for project-specific context (repo structure, test commands, conventions). Having a good global CLAUDE.md is not a reason to skip the project-level one.

**Suggested path:**

Remove the global CLAUDE.md check entirely from `scaffold_claude_md()` (lines 282-287). The function should only skip if the project already has an adequate project-level CLAUDE.md. The global file is irrelevant — it's always available to Claude regardless, and the project file serves a different purpose. This is a 6-line deletion.

**Tests:** `tests/test_autopilot_init.bats`

- `scaffold_claude_md` creates a project CLAUDE.md even when `~/.claude/CLAUDE.md` has 50+ lines
- `scaffold_claude_md` still skips creation when the project already has an adequate CLAUDE.md
- `scaffold_claude_md` still replaces a short or stub project CLAUDE.md

## Task 175: Log Claude session ID after every agent completes

**Objective:**

When a coder, fixer, reviewer, or merger agent finishes, the autopilot log should include the Claude session ID so operators can find the corresponding Claude conversation logs for debugging. Currently `_log_agent_result` in `lib/claude.sh` logs completion status but not the session ID. The session ID is available in the agent's output JSON file (`.session_id` field) which is already passed to this function. Adding it to the log line makes every agent run traceable to its Claude session without having to manually inspect JSON files.

**Suggested path:**

In `_log_agent_result` (`lib/claude.sh` ~line 225), extract the session ID from `output_file` after the existing log line. Use `jq -r '.session_id // empty'` and log the result on a separate INFO line like `"Session ID for {agent_label} task {task_number}: {session_id}"`. If the output file is missing or contains no session ID, skip the session log line silently. This takes ~5 lines of code. Reuse `_extract_session_id` in `lib/fixer-diagnostics.sh` or inline the same `jq` call.

**Tests:** `tests/test_claude.bats`

- Session ID is logged after agent completes successfully
- If the output file exists, autopilot logs the session ID after the agent times out
- Missing or empty output file does not cause errors
- If the output JSON has no session_id field, autopilot logs completion without a session line

## Task 176: Log Claude session ID at agent start by detecting new session file

**Objective:**

Task 175 logs the session ID after an agent finishes. For long-running agents (15min for the fixer and 30min for the coder), operators need to find the live Claude conversation *while the agent is running*. They may need to check whether a fixer is stuck or read the agent's reasoning in real time. Claude Code writes session `.jsonl` files incrementally in the configuration directory's project folder, for example `~/.claude-account2/projects/{project-slug}/{session-id}.jsonl`. The pipeline can detect the new `.jsonl` file shortly after the agent starts and log the session ID and file path.

**Suggested path:**

In `_run_agent_with_hooks` in `lib/claude.sh`, before spawning the agent: snapshot the list of `.jsonl` files in the config dir's project folder. After a short delay (2-3 seconds) or in the background, detect the new `.jsonl` file that appeared. Extract the session ID from the filename (it's the UUID stem). Log it: `"Agent {label} task {N} running as session {id} — log at {path}"`. This detection should be best-effort — if no new file is found within a few seconds, log a warning and continue. The config dir path comes from `CLAUDE_CONFIG_DIR` or defaults to `~/.claude`. The project slug is derived from the working directory path with slashes replaced by dashes.

**Tests:** `tests/test_claude.bats`

- The pipeline detects the new session `.jsonl` file and logs the session ID shortly after the agent starts
- Missing or inaccessible config dir does not block agent execution
- When multiple agents run concurrently, each detects only its own session
- The logged session ID matches the UUID pattern

## Task 177: Log gh CLI stderr instead of swallowing it with 2>/dev/null

**Objective:**

Many `gh` API calls redirect stderr to `/dev/null`, for example `gh pr view ... 2>/dev/null`. When a call fails, the pipeline logs a generic message like "Could not fetch branch name" and discards the `gh` error. Operators cannot tell whether authentication failed, GitHub imposed a rate limit, the network failed, or a token expired. On writing-generator, `fetch_pr_diff` in `lib/reviewer.sh` failed 6 times in a row and permanently paused the reviewer. The cause remains unknown because the pipeline discarded stderr.

Every `gh` call that uses `2>/dev/null` should instead capture stderr and log it on failure. On success, stderr can be discarded.

**Suggested path:**

For each `gh` call that uses `2>/dev/null`, capture stderr to a variable using the pattern `gh ... 2>"$_tmp_err"` or a process substitution, then log the stderr content on failure. The simplest approach: create a small helper like `_run_gh()` that wraps `gh` calls, captures stderr, and on non-zero exit logs the stderr via `log_msg` before returning the error. Then replace the `2>/dev/null` instances with calls to this helper. Focus on `lib/reviewer.sh`, `lib/git-ops.sh`, `lib/merger.sh`, and `lib/postfix.sh` — these are the most impactful call sites.

**Tests:** `tests/test_reviewer.bats`

- When a `gh` call fails, the pipeline logs the error message from stderr
- Successful `gh` call does not log stderr noise
- Generic error messages still appear alongside the captured stderr for context

## Task 178: Reviewer retry should use exponential backoff, not permanent pause

**Objective:**

When the reviewer fails to fetch a PR diff, for example because of a transient GitHub API error, it retries every 15 seconds. After 5 failures, it creates a PAUSE file. A ~75-second GitHub outage can therefore pause the entire pipeline until someone intervenes. Use exponential backoff so the reviewer can recover automatically from transient failures. Reserve a permanent pause for failures that persist much longer.

Currently, `_is_reviewer_paused` in `lib/review-runner.sh` creates a PAUSE file when `reviewer_retry_count > max_retries`. The count increases by 1 on each 15-second cron tick. There is no backoff, cooldown, or time-based reset. A 2-minute API outage permanently exhausts the retry limit.

**Suggested path:**

Replace the simple retry counter with a time-aware approach. Record a `reviewer_cooldown_until` timestamp in state.json (similar to the existing `network_cooldown_until` pattern). On each failure, set the cooldown to an increasing future time. Phase 1 (quick retries): 15s, 30s, 1m, 2m, 4m — totaling ~10 minutes. If still failing, Phase 2 (slow retries): 5m, 10m, 15m, 20m, etc., adding 5 minutes each time with no cap. Log CRITICAL at the Phase 1→2 boundary but keep retrying. During cooldown, the reviewer cron skips without incrementing retries. Also: when the reviewer succeeds, reset both the retry count and any cooldown — `reset_reviewer_retries` already does the count, just add cooldown clearing. Remove the PAUSE file creation from `_is_reviewer_paused` entirely — reviewer failures should never hard-pause the pipeline; they should just keep backing off.

**Tests:** `tests/test_review_runner.bats`

- The first reviewer failure sets a 30s cooldown before the next retry
- Successive failures increase cooldown exponentially
- During a cooldown, the reviewer cron skips the run without incrementing the retry count
- Successful review resets cooldown and retry count
- Reviewer failures never create a PAUSE file
- After ~10 minutes of total failure time (Phase 1 exhausted), logs CRITICAL and enters Phase 2
- Phase 2 retries indefinitely at 5m, 10m, 15m, 20m, ... (adding 5m each time, no cap)
- Reviewer failures never create a PAUSE file, and retries continue indefinitely

## Task 179: RESERVED (fixed manually — RETURN trap leak in _run_with_stderr_capture)

## Task 180: Run tests under set -u to catch unbound variable bugs

**Objective:**

The RETURN trap leak in task 177 crashed every autopilot instance in production but passed all 2636 tests. This happened because bats tests don't run with `set -u` (nounset), while the production entry points do (`set -euo pipefail`). Any code that references an unbound variable silently works in tests but crashes in production. Tests should match production behavior so these bugs are caught before merge.

**Suggested path:**

Create `tests/test_gh.bats` with tests for `_run_with_stderr_capture` and `_run_gh` that run under `set -u` in each test case. This specifically guards against the trap leak regression — if anyone reintroduces a RETURN trap or unbound variable, the test will catch it. Don't modify existing test files or the shared test helper.

**Tests:** `tests/test_gh.bats` (new file)

- `_run_with_stderr_capture` caller does not crash under `set -u` after function returns
- `_run_with_stderr_capture` removes the temporary file on success
- `_run_with_stderr_capture` removes the temporary file on failure
- `_run_with_stderr_capture` logs stderr on command failure

## Task 181: Reviewer retry should use exponential backoff, not permanent pause

**Objective:**

When the reviewer fails to fetch a PR diff, for example because of a transient GitHub API error, it retries every 15 seconds. After 5 failures, it creates a PAUSE file. A ~75-second GitHub outage can therefore pause the entire pipeline until someone intervenes. Use exponential backoff so the reviewer can recover automatically from transient failures. Reserve a permanent pause for failures that persist much longer.

Currently, `_is_reviewer_paused` in `lib/review-runner.sh` creates a PAUSE file when `reviewer_retry_count > max_retries`. The count increases by 1 on each 15-second cron tick. There is no backoff, cooldown, or time-based reset. A 2-minute API outage permanently exhausts the retry limit.

**Suggested path:**

Replace the simple retry counter with a time-aware approach. Record a `reviewer_cooldown_until` timestamp in state.json (similar to the existing `network_cooldown_until` pattern). On each failure, set the cooldown to an increasing future time. Phase 1 (quick retries): 15s, 30s, 1m, 2m, 4m — totaling ~10 minutes. If still failing, Phase 2 (slow retries): 5m, 10m, 15m, 20m, etc., adding 5 minutes each time with no cap. Log CRITICAL at the Phase 1→2 boundary but keep retrying. During cooldown, the reviewer cron skips without incrementing retries. Also: when the reviewer succeeds, reset both the retry count and any cooldown — `reset_reviewer_retries` already does the count, just add cooldown clearing. Remove the PAUSE file creation from `_is_reviewer_paused` entirely — reviewer failures should never hard-pause the pipeline; they should just keep backing off.

**Tests:** `tests/test_review_runner.bats`

- The first reviewer failure sets a 30s cooldown before the next retry
- Successive failures increase cooldown exponentially
- During a cooldown, the reviewer cron skips the run without incrementing the retry count
- Successful review resets cooldown and retry count
- Reviewer failures never create a PAUSE file
- After ~10 minutes of total failure time (Phase 1 exhausted), logs CRITICAL and enters Phase 2
- Phase 2 retries indefinitely at 5m, 10m, 15m, 20m, ... (adding 5m each time, no cap)
---

## Task 182: Auto-pull repo in completed state to pick up remotely-added tasks

**Objective:**

When all tasks are done and the pipeline enters `completed`, it stops pulling from the remote. The dispatcher cannot detect new tasks pushed to `main` until someone manually pulls on the machine. While idle, the dispatcher should periodically run `git pull` to detect new tasks automatically.

**Constraints:**

- Pull only when the pipeline is in `completed`. Never pull while implementing, reviewing, fixing, or merging.
- Pull at most once every 5 minutes to avoid wasting GitHub API calls. Track the last pull time via a simple timestamp (e.g., a file like `.autopilot/last-idle-pull` or a state field).
- If `git pull` fails for any reason, including a network error, merge conflict, or dirty worktree, log a WARNING and continue. A pull failure must never crash the dispatcher.
- Allow only fast-forward pulls on `main`. If the pull would require a merge, skip it and log a warning.
- After a successful pull, `_handle_completed` already detects new task headers and resumes automatically. This logic needs no changes.

**Suggested path:**

Add a helper `_maybe_pull_idle_repo()` called from `_handle_completed` before the task count check. It checks whether 5 minutes have elapsed since the last pull (compare current epoch against a stored timestamp). If so, run `git pull --ff-only origin main` with stderr capture and a timeout. On success, update the timestamp. On failure, log WARNING with the error and update the timestamp anyway (so it doesn't retry every tick). The timestamp can be a simple epoch written to `.autopilot/last-idle-pull` — no need to add it to state.json.

**Tests:** `tests/test_dispatch_helpers.bats`

- The dispatcher attempts a pull when the pipeline is in the completed state and 5+ minutes have elapsed since the last pull attempt
- The dispatcher skips the pull if less than 5 minutes have elapsed since the last pull attempt
- If a pull fails, the dispatcher logs WARNING and continues running
- Non-fast-forward pull is skipped with a warning
- Timestamp file is updated after both successful and failed pulls
- Pull is never attempted when status is not `completed`

## Task 183: Record the resolved Claude model per agent run and in the PR body

**Objective:**

Autopilot configures the model via `AUTOPILOT_CLAUDE_MODEL` (default `"opus"`, `lib/config.sh`), but `"opus"` is a floating alias the Claude CLI resolves to whatever the latest Opus is at run time (e.g. `claude-opus-4-7` vs `claude-opus-4-8`). Right now the *actual* model that did the work is never captured anywhere durable: it is not in `state.json`, not in the pipeline log, and not in the PR. The resolved model only exists inside each agent's output JSON (`.autopilot/logs/{coder,fixer,reviewer-*}-task-N.json`), which is ephemeral and never parsed. This means that for any merged PR we cannot answer "which exact model wrote this?" after the JSON files are cleaned up — a real traceability gap for debugging regressions and for comparing model versions. This task records the resolved model so every agent run is traceable to a concrete model, and surfaces the coder's model on the PR itself.

**Suggested path:**

Two changes, mirroring how Task 175 added session-ID logging:

1. **Per-agent log line.** In `_log_agent_result` (`lib/claude.sh` ~line 249, right after the session-ID block), extract the resolved model from `output_file` and log it as an INFO line like `"Model for ${agent_label} task ${task_number}: ${model}"`. Claude's `--output-format json` exposes the resolved model in the result JSON — **verify the exact field at implementation time**: it is either a top-level `.model` string or the key(s) of the `.modelUsage` object (e.g. `jq -r '.modelUsage | keys | join(",") // empty'`, falling back to `.model // empty`). If neither is present, skip silently — never error. Reuse the existing `[[ -f "$output_file" ]]` guard and `jq ... 2>/dev/null` pattern already in that function.

2. **PR body attribution.** In `generate_pr_body` (`lib/git-pr.sh:328`), after building `body`, append a footer line recording the coder's resolved model, e.g. `\n\n---\n_Implemented by ${model} via autopilot._`. Read the model from the coder output JSON for that task (`${project_dir}/.autopilot/logs/coder-task-${task_number}.json`) using the same extraction as step 1. If the file or field is missing, fall back to the configured `AUTOPILOT_CLAUDE_MODEL` value so the footer still shows the intended alias; if that is also empty, omit the footer entirely. Do not let a missing file break PR body generation.

Keep both extractions DRY: add a small helper like `_extract_resolved_model()` in `lib/claude.sh` that takes an output-JSON path and echoes the resolved model (or empty), and call it from both sites.

**Tests:** `tests/test_claude.bats` and `tests/test_git_ops.bats`

- Autopilot logs the resolved model after a coder, fixer, or reviewer agent completes successfully
- If the output JSON contains `.modelUsage` keys, autopilot logs the model names
- If the output JSON has no model field, autopilot logs completion without a model line or an error
- Missing output file does not cause errors
- PR body includes the coder's resolved model footer when the coder JSON has one
- PR body falls back to the configured `AUTOPILOT_CLAUDE_MODEL` when the coder JSON is missing or has no model field
- If neither a resolved model nor a configured model is available, PR body generation succeeds without a footer

## Task 184: Fix PR model footer reading the coder JSON from the worktree instead of the project dir

**Objective:**

Task 183's PR-body model footer (`_build_model_footer` in `lib/git-pr.sh`) never shows the resolved model in practice — it always falls back to the configured `AUTOPILOT_CLAUDE_MODEL` alias (e.g. `opus`). Confirmed in production: writing-generator PRs #120 and #121 both show `_Implemented by opus via autopilot._`, even though the pipeline log recorded `Model for Coder task 115: claude-opus-4-8` for the same run. The cause is a path mismatch between where the coder JSON is *written* and where the footer *reads* it:

- The coder saves the JSON in the **main project directory**. `lib/coder.sh:205` calls `_save_coder_output "$project_dir" ...` to write `${project_dir}/.autopilot/logs/coder-task-N.json`. The code that logs `Model for Coder task N` also uses `project_dir` and reads the file successfully.
- But the footer is fed the **task worktree**, not the project dir: `lib/dispatch-helpers.sh:833` calls `generate_pr_body "$task_dir" "$task_number" ...`, where `task_dir` comes from `resolve_task_dir` (the feature-branch worktree). `_build_model_footer` then looks for `${task_dir}/.autopilot/logs/coder-task-N.json`, which does not exist inside the worktree, so `_extract_resolved_model` returns empty and the footer falls back to the alias every time.

Every PR footer shows the wrong model, although the coder JSON in the project directory and the pipeline log both contain the resolved model.

**Suggested fix (follow the bug-fix workflow and write the failing test first):**

1. Add a test that calls `generate_pr_body` (or `_build_model_footer` directly) with a `task_dir` that differs from `project_dir`. Put the coder JSON only under `project_dir/.autopilot/logs/`. Assert that the footer contains the resolved model (e.g. `claude-opus-4-8`) instead of the alias. Confirm that the test **fails** before the fix.
2. Fix the lookup so the footer reads the coder JSON from the **project dir**, not the worktree. The cleanest options: (a) pass `project_dir` to `generate_pr_body` for the footer lookup while still using `task_dir` for the diff, or (b) give `_build_model_footer` an explicit `project_dir` parameter (separate from the diff/worktree dir) and update the `dispatch-helpers.sh:833` call site accordingly. Prefer the approach that keeps `generate_pr_body`'s diff generation pointed at the worktree (so the diff is still correct) while pointing the coder-JSON lookup at the main project dir.
3. Run the test and confirm it passes. Run all of `tests/test_git_ops.bats` and any `generate_pr_body` tests to check for regressions.

**Tests:** `tests/test_git_ops.bats`

- Footer shows the resolved model when the coder JSON lives under `project_dir` but `task_dir` is a different worktree path (reproduces the bug)
- Footer still falls back to the configured alias when no coder JSON exists under `project_dir`
- `generate_pr_body` still uses the worktree (`task_dir`) to generate the diff. The PR body summary stays unchanged.
- Footer omits cleanly (no crash) when neither a resolved model nor a configured alias is available

## Task 185: Capture and log git stderr in self-update instead of swallowing it with `2>/dev/null`

**Objective:**

Autopilot self-update has been silently failing to pull for ~2 months on a production machine. The pipeline log shows `Self-update: git fetch failed` **464 times** (vs only 4 successful updates), but the *reason* is unknowable because `check_self_update` in `lib/self_update.sh` runs the fetch and merge with `2>/dev/null`, discarding the actual git error. The repo is public and fetch succeeds in every condition reproducible interactively (standalone and highly concurrent), so the failure is environment/timing-specific to the launchd dispatcher runtime — exactly the case where the swallowed stderr is the only thing that could tell us the cause (`Could not resolve host`, `unable to access ... 443`, `cannot lock ref`, `timeout`, etc.). As long as the error is discarded, "wait for the next failure" yields no information. This is the same `2>/dev/null` anti-pattern Task 177 removed elsewhere — it just never covered `lib/self_update.sh`.

**Suggested path:**

In `check_self_update` (`lib/self_update.sh`), stop discarding git stderr on the two operations that can fail:

1. **Fetch** (`self_update.sh:86`): capture combined stderr and include it in the existing WARNING. Replace
   ```bash
   if ! timeout 30 git -C "$install_dir" fetch origin main 2>/dev/null; then
     log_msg "$project_dir" "WARNING" "Self-update: git fetch failed (${install_dir})"
   ```
   with a capture, e.g.
   ```bash
   local fetch_err
   if ! fetch_err="$(timeout 30 git -C "$install_dir" fetch origin main 2>&1)"; then
     log_msg "$project_dir" "WARNING" \
       "Self-update: git fetch failed (${install_dir}): ${fetch_err}"
   ```
2. **Fast-forward merge** (`self_update.sh:93`). Capture stderr and include it in the `fast-forward merge failed` WARNING.

Keep the rest of the control flow unchanged. On failure, still call `write_marker_timestamp` and `return 0` so self-update never blocks the dispatcher tick. Combine multi-line stderr into one log line (e.g. `tr '\n' ' '`). Do not log on success. Consider limiting very long stderr to, for example, 500 characters so one error cannot fill the log.

**Tests:** `tests/test_self_update.bats`

- When mock git returns a non-zero status and writes a known string to stderr, the `git fetch` WARNING includes that string.
- A failing fast-forward merge logs a WARNING that includes the merge stderr
- A successful fetch and merge log no stderr and still report `updated to <sha>` when HEAD advances.
- Self-update returns success when fetch or merge fails so the dispatcher tick can continue.
- Multi-line stderr is collapsed to a single log line

## Task 186: Include cache tokens in the performance-summary Total row

**Objective:**

The PR-comment performance table (`build_performance_summary`, `lib/perf-summary.sh`) has `Cache Read` and `Cache Create` columns that are populated for every per-phase row — Coder, Fixer, Review, Merger — via `_format_phase_row` (`lib/perf-summary.sh:80`), and the Review row even sums cache across reviewer personas in `_aggregate_reviewer_data` (`lib/perf-summary.sh:258`). But the bold **Total** row drops both: it hardcodes `—` in the Cache Read and Cache Create cells (`lib/perf-summary.sh:219`) because `_accumulate_totals` (`lib/perf-summary.sh:225`) never sums them — it accumulates only wall, turns, in, out, and cost (`lib/perf-summary.sh:229-235`), even though it already parses `cache_r`/`cache_c` from `raw_data` at line 228 and then ignores them. The result: every PR comment shows real cache numbers per phase but a blank cache total, so a reader can't see the task's total cache-read / cache-creation tokens at a glance (cache reads are the bulk of token volume on most runs, so the most important number is the one that's missing). The data is already parsed upstream — `_parse_agent_json` emits `cache_read|cache_create` (`lib/metrics.sh:350-363`); only the totaling and the two Total-row cells are missing.

**Suggested path:**

1. In `build_performance_summary` (`lib/perf-summary.sh:160`), add `local total_cache_r=0 total_cache_c=0` alongside `total_in` and `total_out`.
2. In `_accumulate_totals` (`lib/perf-summary.sh:225`), after the `total_out` line (line 232), add `total_cache_r=$(( total_cache_r + cache_r ))` and `total_cache_c=$(( total_cache_c + cache_c ))`. These consume the `cache_r`/`cache_c` locals already read at line 228, and rely on the same bash dynamic-scope pattern the function already uses to mutate `total_in`/`total_out` in the caller.
3. In the Total row (`lib/perf-summary.sh:219`), replace the two `—` placeholders in the Cache Read and Cache Create positions with `**$(_format_number "$total_cache_r")**` and `**$(_format_number "$total_cache_c")**`, mirroring how `total_in`/`total_out` are already rendered in that same row.

Change only the two cache cells in the Total row. Keep `—` in the API column. Leave the per-phase rows and `_aggregate_reviewer_data` unchanged. They already report the correct values.

**Tests:** `tests/test_perf_summary.bats`

- When at least one phase reports cache-read tokens, the Total row replaces `—` with the sum of Cache Read across all phases.
- The Total row replaces `—` with the sum of Cache Create across all phases.
- For a multi-phase task, each cache total equals the sum of the Coder, Fixer, aggregated Review, and Merger values for that column.
- When every phase reports zero cache tokens, both cache cells in the Total row display the formatted value `0` in place of `—`.
- Existing Total-row columns (Tokens In, Tokens Out, Turns, Cost, Wall, Retries) are unchanged

## Task 187: Add an estimated reasoning/visible split for output tokens in the performance summary

**Objective:**

This builds on Task 186 (same table, same file). The performance table's `Tokens Out` column reports `usage.output_tokens` from each agent's result JSON, which for Claude `--output-format json` runs **includes both the visible answer and the model's hidden thinking/reasoning tokens** — typically the large majority of output on these single-shot agents. The API exposes no separate reasoning field, so today the table can't show how much of `Tokens Out` was thinking versus actual visible output. But the Claude CLI does expose the visible final text in `.result` of each agent JSON (confirmed present as a string), and the sibling culture project established a calibrated estimator `visible_tokens ≈ 0.328 × visible_chars` (2.78% holdout MAPE on 40k-char prose chapters, ground-truthed via the count_tokens API). This task surfaces a reasoning-vs-visible split in the PR comment so each run shows roughly how many output tokens went to thinking. The split is explicitly an **estimate** (the constant was calibrated on prose, and autopilot output is code-heavy), so it must be labelled as such and the constant kept in one place for recalibration.

**Suggested path:**

Compute the estimate where the JSON is already parsed (`_parse_agent_json`), thread one new field through every consumer, then render it.

1. **Estimator constant.** In `lib/metrics.sh`, add a named readonly near the other readonlies at the top, e.g. `readonly _VISIBLE_TOKENS_PER_CHAR="0.328"`, with a comment: calibrated on culture prose against the count_tokens API; approximate for autopilot's code-heavy output; recalibrate here.
2. **Measure visible text and estimate token counts** in `_parse_agent_json` (`lib/metrics.sh:339`). Read the visible length with `visible_chars="$(jq -r '(.result // "") | length' "$json_file" 2>/dev/null)" || visible_chars=0` and validate it with `_validate_int`. Use awk to compute `visible_tokens = round(_VISIBLE_TOKENS_PER_CHAR × visible_chars)`. See `lib/perf-summary.sh:235` for the existing use of awk for floating-point arithmetic. Clamp the result to `0 ≤ visible_tokens ≤ output_tokens`, then compute `reasoning_tokens = output_tokens − visible_tokens`. Append **`reasoning_tokens` as a new 9th field** to the pipe-delimited string echoed at `lib/metrics.sh:363`. The string should end with `...|${cache_create}|${cost}|${reasoning_tokens}`.
3. **Update every `_parse_agent_json` consumer to read 9 fields.** This is mandatory, not optional: an 8-var `IFS='|' read` folds the 9th field into the last var, corrupting `cost`. The consumers are:
   - `lib/metrics.sh` `_parse_agent_usage` — the `IFS='|' read` at `lib/metrics.sh:383`; add the trailing `reasoning_tokens` var. It does **not** get written to `token_usage.csv` — the CSV schema (`_USAGE_HEADER`, `lib/metrics.sh:25`) stays unchanged and is out of scope.
   - `lib/perf-summary.sh` `_format_phase_row` (read at `:69`), `_accumulate_totals` (read at `:228`), and `_aggregate_reviewer_data` (read at `:252`) — add the trailing var to each `read`.
4. **Render the split** in `build_performance_summary` (`lib/perf-summary.sh`):
   - Add a `Reason (est)` column immediately after `Tokens Out` in the header (`:143`) and a matching separator cell (`:145`). `Tokens Out` still reports the actual total. Estimated visible output is `Tokens Out − Reason (est)`.
   - In `_format_phase_row` (`:80`), render the per-phase `reasoning_tokens` in the new column via `_format_number`.
   - In `_format_phase_only_row` (`:91`), add one `—` cell to keep the test-gate row aligned with the other rows.
   - Add `total_reasoning` to the totals locals (`:160`), accumulate it in `_accumulate_totals`, sum it across reviewers in `_aggregate_reviewer_data` (mirroring `total_cr`/`total_cc`), and render it in the **Total** row (`:219`).
   - Add a one-line footnote beneath the table: `_Reason (est) = output − round(0.328 × visible chars); thinking tokens aren't reported by the API and are estimated._`
5. Add only the new column, the footnote, and the final pipe-delimited field. Keep all existing columns and values unchanged, including Task 186's cache totals.

**Tests:** `tests/test_perf_summary.bats` and `tests/test_metrics.bats`

- `_parse_agent_json` appends a reasoning field equal to `output_tokens − round(0.328 × len(.result))` for a JSON with a known `.result` and `output_tokens`
- reasoning estimate clamps to `0` when `round(0.328 × visible_chars)` exceeds `output_tokens` (visible never exceeds total output)
- reasoning estimate equals `output_tokens` when `.result` is empty or missing (all output counted as reasoning)
- per-phase rows render the `Reason (est)` column; the Total row shows reasoning summed across phases
- Reviewer aggregation sums reasoning estimates across personas as it already does for cache tokens.
- Adding the new column leaves `Tokens Out` and the Task 186 cache totals unchanged.
- every existing consumer still reads the correct `cost` after the 9th field is added (no off-by-one in any `IFS='|' read`)

## Task 188: Add model-attribution footers to reviewer, fixer, and merger PR comments

**Objective:**

The coder is the only agent whose work is attributed to a model: `_build_model_footer` (`lib/git-pr.sh:384`) appends `_Implemented by claude-opus-4-8 via autopilot._` to the PR body by reading `.autopilot/logs/coder-task-N.json` via `_extract_resolved_model` (`lib/claude.sh:231`, "primary" mode). Every other agent-posted comment is anonymous about which model produced it: reviewer comments end with only `*Reviewed at commit <sha>*` (`format_review_comment`, `lib/reviewer-posting.sh:34`), the fixer result comment (`_build_fixer_result_comment`, `lib/pr-comments.sh:156`) has no attribution at all, and the merger rejection comment ends with the generic `*This comment was posted by the Autopilot merger agent.*` (`_post_rejection_comment`, `lib/merger.sh:350`). The agent output JSONs needed for attribution already exist for all of these phases — `reviewer-<persona>-task-N.json`, `fixer-task-N.json`, `merger-task-N.json` under `.autopilot/logs/` — so this is purely a matter of extracting a shared footer builder and threading it into each comment. The goal: every PR-visible artifact (PR body, each reviewer comment, fixer comment, merger rejection) states which model produced it.

**Suggested path:**

1. **Generalize the footer builder.** Move the model-resolution core of `_build_model_footer` into a shared helper in `lib/claude.sh` next to `_extract_resolved_model`, e.g. `build_model_attribution project_dir agent_label task_number verb` that locates `.autopilot/logs/<agent_label>-task-<N>.json`, extracts the model in "primary" mode, falls back to `AUTOPILOT_CLAUDE_MODEL`, and echoes a one-line footer like `_<Verb> by <model> via autopilot._` (empty output when no model is resolvable, mirroring the current omit-entirely behavior). Keep `_build_model_footer` in `lib/git-pr.sh` as a thin wrapper (verb "Implemented", label "coder") so the PR-body footer text is byte-identical to today.
2. **Reviewer comments.** `format_review_comment` (`lib/reviewer-posting.sh:34`) currently takes persona/sha/text only — thread the task number (and project dir) through from its caller so it can call the helper with label `reviewer-<persona>` and verb "Reviewed". Append the attribution line after the existing `*Reviewed at commit <sha>*` line. Note the reviewer JSON naming is `reviewer-<persona>-task-N.json`, not `<agent>-task-N.json` — the helper's label argument must accommodate that.
3. **Fixer comment.** `_build_fixer_result_comment` (`lib/pr-comments.sh:156`) already receives `project_dir` and `task_number`. Append `---` followed by the attribution footer to the returned body. Use the verb "Fixed" and label "fixer".
4. **Merger rejection comment.** In `_post_rejection_comment` (`lib/merger.sh:350`), replace the generic trailer with (or append after it) the attribution footer (verb "Reviewed", label "merger"). The function currently doesn't receive `task_number` — thread it from `run_merger`.
5. Attribution must stay best-effort: a missing/corrupt JSON yields an empty footer and never fails the comment post. Do not touch the perf-summary or session-summary comments — those are aggregate tables, out of scope.

**Tests:** `tests/test_reviewer_posting.bats`, `tests/test_pr_comments.bats`, `tests/test_merger.bats`, `tests/test_claude.bats`, `tests/test_git_pr.bats`

- `build_model_attribution` echoes `_Reviewed by <model> via autopilot._` when the agent JSON has a `.modelUsage` key. It produces no output when the JSON is missing and `AUTOPILOT_CLAUDE_MODEL` is unset.
- `build_model_attribution` falls back to `AUTOPILOT_CLAUDE_MODEL` when the JSON exists but has no model fields
- reviewer comment body includes the attribution line with the model from `reviewer-<persona>-task-N.json` for that persona (two personas with different `.modelUsage` keys attribute independently)
- The fixer result comment includes the attribution footer when `fixer-task-N.json` resolves a model. Otherwise, the comment omits both the footer and `---`.
- merger rejection comment includes the attribution footer
- The PR body footer stays unchanged. The existing footer tests in `test_git_pr.bats` still pass with the wrapper.

## Task 189: Add AUTOPILOT_CLAUDE_EFFORT config and include effort level in model attribution

**Objective:**

Autopilot pins the model (`AUTOPILOT_CLAUDE_MODEL`, default `opus`) but has no control over — and no record of — the effort level its agents run at. Effort currently comes implicitly from each account's `settings.json` (`effortLevel`, e.g. `~/.claude-account1/settings.json`), so two runs can behave very differently with nothing in the PR trail or logs explaining why. The Claude CLI exposes a first-class `--effort <level>` flag (allowed values: `low`, `medium`, `high`, `xhigh`, `max` — confirmed via `claude --help`). This task (a) adds an `AUTOPILOT_CLAUDE_EFFORT` config variable wired into the Claude command builder, and (b) extends the Task 188 model attribution so footers and logs report effort alongside the model, e.g. `_Implemented by claude-opus-4-8 (high effort) via autopilot._`. Builds on Task 188 — the shared `build_model_attribution` helper is the single place the footer text is rendered.

**Suggested path:**

1. **Config variable.** Register `AUTOPILOT_CLAUDE_EFFORT` in `lib/config.sh`: add it to the accepted-variable list (alongside `AUTOPILOT_CLAUDE_MODEL`, `lib/config.sh:18`) and to the defaults block (`lib/config.sh:123`) with default `""` (empty = don't pass the flag; the account's `settings.json` effortLevel continues to apply). Validate on load: non-empty values must be one of `low|medium|high|xhigh|max`, anything else fails fast with a clear CRITICAL message. It participates in the standard env > file > default precedence and the effective-config startup log like every other var.
2. **Command builder.** In `_build_base_cmd_args` (`lib/claude.sh:139`), after the `--model` block, append `--effort "$AUTOPILOT_CLAUDE_EFFORT"` when the variable is non-empty. This automatically covers every agent (coder, fixer, reviewers, merger, summarizer) since they all build commands through this path.
3. **Effort resolution for attribution.** Add a helper next to `_extract_resolved_model` in `lib/claude.sh`, e.g. `_resolve_effort_level config_dir`: echo `AUTOPILOT_CLAUDE_EFFORT` if set; otherwise read `.effortLevel` from `<config_dir>/settings.json` (the agent's config dir — `AUTOPILOT_CODER_CONFIG_DIR` / `AUTOPILOT_REVIEWER_CONFIG_DIR` etc., falling back to `~/.claude`) via `jq -r`; echo empty if neither exists. Best-effort, never fails.
4. **Render in attribution.** In `build_model_attribution` from Task 188, display `<model> (<effort> effort)` when the resolved effort level is non-empty. Otherwise, display the model alone exactly as today. This change applies to the PR body, reviewer, fixer, and merger footers.
5. **Log it.** In `_log_agent_result` (`lib/claude.sh:258`), extend the existing `Model for <agent> task N: <model>` line to append ` (effort: <level>)` when resolvable, so `.autopilot/` logs carry the same information as the PR trail.
6. Update `examples/autopilot.conf` (commented-out `AUTOPILOT_CLAUDE_EFFORT=` line with the allowed values) and the config docs if `docs/` documents the schema.

**Tests:** `tests/test_config.bats`, `tests/test_claude.bats`

- Config loading accepts `low`, `medium`, `high`, `xhigh`, and `max`. An invalid value such as `turbo` causes a non-zero exit.
- default is empty and `build_claude_cmd` output contains no `--effort` in that case
- `build_claude_cmd` includes `--effort high` when `AUTOPILOT_CLAUDE_EFFORT=high` (env var wins over a conflicting file value, per standard precedence)
- `_resolve_effort_level` prefers `AUTOPILOT_CLAUDE_EFFORT` over the config dir's `settings.json`, falls back to `settings.json` `.effortLevel` when unset, and echoes empty when neither is available (missing or malformed settings.json must not error)
- `build_model_attribution` renders `<model> (high effort)` when effort resolves and exactly the Task 188 format when it doesn't
- `_log_agent_result` includes the effort suffix in the model log line when the effort level resolves.

## Task 190: Per-step model selection (coder, fixer, reviewers per-persona, merger)

**Objective:**

`_build_base_cmd_args` (`lib/claude.sh:139`) reads the global `AUTOPILOT_CLAUDE_MODEL` and appends one `--model` flag for the coder, fixer, all reviewer personas, and merger. No step can select a different model. For example, the security reviewer persona sometimes triggers refusals on one model family. Selecting a different model for that persona alone would address the problem. Autopilot already selects accounts per agent with `AUTOPILOT_CODER_CONFIG_DIR` and `AUTOPILOT_REVIEWER_CONFIG_DIR`. Add model overrides with the precedence **per-persona > per-agent > global `AUTOPILOT_CLAUDE_MODEL`**. The config uses a static allowlist (`_AUTOPILOT_KNOWN_VARS`, `lib/config.sh:15`) and must run on Bash 3.2, which lacks associative arrays. Any file in `reviewers/` can define a persona, so use a single map-style variable for persona overrides instead of a dynamic variable for each persona. The attribution code from Tasks 188/189 reads the *resolved* model from each agent's output JSON, so footers and logs will still report the model used.

**Suggested path:**

1. **Config variables.** Register the following variables in `_AUTOPILOT_KNOWN_VARS` and the defaults block (`lib/config.sh:123`). Set each default to `""` to inherit the global model.
   - `AUTOPILOT_CODER_MODEL`, `AUTOPILOT_FIXER_MODEL`, `AUTOPILOT_MERGER_MODEL`, `AUTOPILOT_REVIEWER_MODEL` (applies to all personas)
   - `AUTOPILOT_REVIEWER_MODELS` maps personas to models with comma-separated `persona=model` entries, e.g. `security=sonnet,design=opus`. It overrides `AUTOPILOT_REVIEWER_MODEL` only for the named personas. Parse the entries in a small helper that splits strings without associative arrays. Skip malformed entries and log a WARNING.
2. **Resolution helper.** Add `resolve_agent_model agent [persona]` in `lib/claude.sh` (or config.sh): for `reviewer` look up the persona in `AUTOPILOT_REVIEWER_MODELS`, then `AUTOPILOT_REVIEWER_MODEL`; for other agents the matching `AUTOPILOT_<AGENT>_MODEL`; fall back to `AUTOPILOT_CLAUDE_MODEL`. Echo the result (possibly empty = let the CLI default apply).
3. **Override mechanism.** `_build_base_cmd_args` currently reads `AUTOPILOT_CLAUDE_MODEL` directly. Change it to prefer a scoped override, e.g. `local model="${AUTOPILOT_MODEL_OVERRIDE:-${AUTOPILOT_CLAUDE_MODEL:-}}"`. Each spawn site sets a `local AUTOPILOT_MODEL_OVERRIDE="$(resolve_agent_model ...)"` before its `run_claude` / `_run_agent_with_hooks` call (bash dynamic scoping carries it into the builder, the same pattern `_BASE_CMD_ARGS` already relies on). Avoid passing a second `--model` via run_claude's extra-args — duplicate-flag behavior is the CLI's business, not something to depend on. Spawn sites:
   - coder: `lib/coder.sh` (~line 200, `_run_agent_with_hooks`)
   - fixer: `lib/fixer.sh` (~lines 381/413). `_fixer_health_check` at line 349 should also use the fixer's model.
   - reviewer: `lib/reviewer.sh` (~line 384ff). Pass the persona name to the resolution helper where each persona's subprocess invokes Claude.
   - merger: `lib/merger.sh` (~line 464)
   Leave auxiliary calls (PR-body generation, summarizer, diagnose, spec review) on the global model unless including them is trivial.
4. **Startup logging.** When loading the config, log the effective model for each step with a non-empty override alongside the existing effective-config output.
5. Add commented-out examples to `examples/autopilot.conf`. Include `# AUTOPILOT_REVIEWER_MODELS="security=sonnet"` for the security persona.

**Tests:** `tests/test_config.bats`, `tests/test_claude.bats`, and the agent test files touched (`tests/test_coder.bats`, `tests/test_fixer.bats`, `tests/test_reviewer.bats`, `tests/test_merger.bats`)

- `resolve_agent_model coder` echoes `AUTOPILOT_CODER_MODEL` when set, and falls back to `AUTOPILOT_CLAUDE_MODEL` when empty
- `resolve_agent_model reviewer security` prefers the `security=` entry in `AUTOPILOT_REVIEWER_MODELS` over `AUTOPILOT_REVIEWER_MODEL`, which in turn beats the global
- A persona absent from `AUTOPILOT_REVIEWER_MODELS` uses `AUTOPILOT_REVIEWER_MODEL`. Entries for other personas have no effect.
- The helper skips malformed `AUTOPILOT_REVIEWER_MODELS` entries with no `=` or an empty model and logs a WARNING. It still resolves valid entries.
- `_build_base_cmd_args` emits `--model <override>` when `AUTOPILOT_MODEL_OVERRIDE` is set and exactly one `--model` flag in all cases
- coder/fixer/reviewer/merger spawn commands (captured via mocked claude) carry their per-agent model; with no overrides set, all carry the global model (behavior unchanged)

## Task 191: Make log rotation run across dispatcher ticks

**Class:** possible bug
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 3 (PR #223), 2026-09-23.

**Objective:**

`log_msg` in `lib/state.sh` calls `_rotate_log` only when `_LOG_MSG_COUNT` reaches `_LOG_ROTATE_INTERVAL` (1000) at lines 190-220. Each dispatcher or reviewer tick starts a new process with the counter at 0 and logs only a few lines. The counter never reaches 1000, so the log never rotates. On 2026-09-23, the report verified that this repo's `.autopilot/logs/pipeline.log` contained 1,302,474 lines (100 MB) dating back to 2026-03-09. The default limit is `AUTOPILOT_MAX_LOG_LINES=50000`. On 2026-09-24, the log contained 1,304,483 lines. The comments at `lib/state.sh:214-216` and `:226-227` say the log can exceed the limit by at most `_LOG_ROTATE_INTERVAL - 1` lines. That bound applies only within one process.

**Suggested path:**

Write the failing test first: log from many separate processes, each logging fewer than 1000 messages, into a log that is already above `AUTOPILOT_MAX_LOG_LINES`, and assert that the log gets rotated. Then make rotation happen across processes and update the two comments to the limit that then holds. The counter exists so that `log_msg` does not run `wc -l` on every message (`lib/state.sh:184-187`); keep that property.

**Tests:** `tests/test_state.bats`

- a log above `AUTOPILOT_MAX_LOG_LINES` is rotated when the messages come from separate processes that each log fewer than 1000 lines
- `log_msg` still does not count the file's lines on every message

## Task 192: Stop `check_self_update` from ending entry points with status 128 on a detached HEAD

**Class:** possible bug
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 1 (PR #220) and pass 3 (PR #223), 2026-09-23.

**Objective:**

`lib/self_update.sh:50` says `check_self_update` "never returns failure". Line 84 runs `current_branch="$(git -C "$install_dir" symbolic-ref --short HEAD 2>/dev/null)"`. On a detached HEAD that command exits 128, and `bin/autopilot-review` (`set -euo pipefail`, line 10) exits with status 128 at its `check_self_update` call (line 80). The report reproduced this on 2026-09-23: 9 bats tests that run `bin/autopilot-review` failed in a detached worktree and passed on a branch. `bin/autopilot-dispatch` makes the same call under `set -euo pipefail` (lines 6 and 56); the report did not test it on a detached HEAD. The live install is on `main`, so the daemon is not affected today.

**Suggested path:**

Write the failing test first: run `check_self_update` under `set -euo pipefail` with the install directory on a detached HEAD. Resolved when it returns 0 and logs the existing "install dir not on main branch" skip, as the comment at line 50 states, and both entry points exit 0 on a detached HEAD.

**Tests:** `tests/test_self_update.bats`

- `check_self_update` returns 0 and logs the skip when the install directory is on a detached HEAD, under `set -euo pipefail`
- `bin/autopilot-review` and `bin/autopilot-dispatch` do not exit 128 when the install is on a detached HEAD

## Task 193: Check whether the entry-point bats tests self-update the checkout they run from

**Class:** possible bug (test code)
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 1 (PR #220), 2026-09-23.

**Objective:**

The bats tests that run the entry points, for example in `tests/test_deploy_smoke.bats`, `tests/test_review_cron.bats` and `tests/test_review_standalone.bats`, reach `check_self_update` for the checkout that contains `bin/`. A `make gate` run on 2026-09-23 wrote `.autopilot_self_update` into the PR worktree. From reading the code, the report expects that `make test` in a checkout on `main` would also run `git fetch origin main` and `git merge --ff-only origin/main` in that checkout once the marker is older than 300 s. Reported, not verified: the report did not run that case.

**Suggested path:**

First run an entry-point test in a throwaway clone on `main` with a marker older than `AUTOPILOT_SELF_UPDATE_INTERVAL`. Record whether `git fetch` or `git merge` runs. If either command runs, write a test that fails before the fix. Then stub or disable the self-update check in the tests so no test changes its own checkout. If neither command runs, explain why in a comment in the shared test helper.

**Tests:** the entry-point test files named above

- running the entry-point tests in a clone on `main` with an old marker leaves that clone's `HEAD` and `.git/FETCH_HEAD` unchanged

## Task 194: Record the real exit status in `_on_loop_exit`

**Class:** possible bug
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 3 (PR #223), 2026-09-23.

**Objective:**

`_on_loop_exit` in `lib/live-test-run.sh:228` runs `local trap_exit_code=$?` (line 234) after three `local` assignments (`run_dir`, `repo_dir`, `flag_keep`). At that point, `$?` is the exit status of the last `local`, which is 0. If the loop has not written `exit_code`, the handler records 0 regardless of the loop's exit status. The report identified this behavior by reading the code and did not verify it by running the loop.

**Suggested path:**

Write the failing test first: trigger the EXIT trap after a non-zero exit with no `exit_code` file in the run directory, and assert that the file holds the non-zero status. Resolved when the handler records the status the loop exited with.

**Tests:** `tests/test_live_test_run.bats`

- after a non-zero exit with no `exit_code` file, `_on_loop_exit` writes that non-zero status
- an `exit_code` file the loop already wrote is left unchanged

## Task 195: Call or remove `_is_allowed_lint_cmd` and `_LINT_ALLOWLIST`

**Class:** possible bug (unused code)
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 3 (PR #223), 2026-09-23.

**Objective:**

`lib/detect.sh:14` defines `_LINT_ALLOWLIST`, and `lib/detect.sh:149` defines `_is_allowed_lint_cmd`. No file in `lib/` or `bin/` other than `lib/detect.sh` calls them; only `tests/test_testgate.bats` (from line 360) does. The test command's allowlist check, `_is_allowed_cmd`, is called at `lib/testgate.sh:103`. So either a lint command is run without the matching check, or the lint allowlist is dead code. Reported, not verified.

**Suggested path:**

Find where the detected lint command runs, for example in the lint Stop hook that `lib/hooks.sh` installs. If the command needs an allowlist check, write a failing test first, then add the call. Otherwise, remove both definitions and their tests.

**Tests:** `tests/test_testgate.bats`, and `tests/test_hooks.bats` if the call is added

- the check rejects a detected lint command if its first word is missing from the allowlist, or the change removes the allowlist and its tests

## Task 196: Call or remove `commit_changes` in `lib/git-ops.sh`

**Class:** possible bug (unused code)
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5 pass 1, 2026-09-23.

**Objective:**

`commit_changes` (`lib/git-ops.sh:384`) has no caller in `lib/` or `bin/`. Only `tests/test_git_ops_pr.bats` and `tests/test_git_ops_edge.bats` call it. The report did not look further.

**Suggested path:**

Check the history for the caller that used it and whether a pipeline step should still commit through it. If none should, remove the function and its tests. If one should, add the call with a failing test first.

**Tests:** `tests/test_git_ops_pr.bats`, `tests/test_git_ops_edge.bats`

- `make test` and `make lint` pass after the change

## Task 197: Stop `make_calls()` from counting the word `make` inside a message

**Class:** possible bug
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, tooling fix A (PR #224), 2026-09-23.

**Objective:**

`make_calls()` in `scripts/check_gate_wiring.py:220` uses `MAKE_CALL_PATTERN` (line 34), `(?:\$\(MAKE\)|\bmake\b)([^;&|\n]*)`, which matches the word `make` anywhere in a recipe line. A stage recipe line such as `echo "run make lint"` would count `lint` as wired. The report checked on 2026-09-23 that the recipes of the current stages and of `lint` and `test` contain no such line; the only matches are the real `make lint` and `make test` in `check`.

**Suggested path:**

Write a failing test first. In a stage recipe, mention `make lint` only inside an `echo` string. Omit `lint` from every stage list and make sure no recipe calls it. Assert that the check reports `lint` as not wired. Then change the matching so the new test and the existing recipe-call tests pass.

**Tests:** `tests/tooling/test_check_gate_wiring.py`

- a target named only inside a quoted string in a stage recipe is reported as not wired
- `check` still wires `lint` and `test` through its `make lint` and `make test` calls

## Task 198: Remove the empty `<type>/` directory that `make merge` leaves behind

**Class:** possible bug
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c passes 1-3 and tooling fix (PRs #220, #222, #224), 2026-09-23.

**Objective:**

`scripts/worktree.sh` creates each worktree at `<outer>/<type>/<name>`. `cleanup_merged_worktree` in `scripts/merge.py:93` runs `git worktree remove` on it and leaves the empty `<outer>/<type>/` directory. The lane removed `~/projects/autopilot/feat/`, `docs/` and `fix/` with `rmdir` after its merges on 2026-09-23.

**Suggested path:**

Write a failing test first. Run the cleanup on a worktree at `<outer>/<type>/<name>` and assert that `<outer>/<type>/` no longer exists. The cleanup must remove an empty `<type>/` directory and keep one that still contains another worktree.

**Tests:** `tests/tooling/test_merge_cleanup.py`

- after the cleanup, an empty `<outer>/<type>/` directory no longer exists
- the cleanup keeps a `<type>/` directory that contains another worktree

## Task 199: Correct stale claims in `README.md` and `CLAUDE.md`

**Class:** stale claim
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 2 (PR #222), 2026-09-23.

**Objective:**

Each statement below contradicts the code (lines checked on `origin/main` `c0e4d98`):

- `README.md:58` says the coder runs "with real-time lint/test hooks". `lib/hooks.sh` installs the lint, test and push hooks as Claude Code Stop hooks (line 91), which run when the agent stops, not after each edit.
- `README.md:230-233` lists `autopilot live-test run`, `status` and `clean`. There is no `autopilot` binary. The entry point is `bin/autopilot-live-test`.
- The fenced Project Layout block at `README.md:265` and `:271` lists 46 modules and 83 test files (~2400 tests). On 2026-09-23 there were 53 `lib/*.sh` files, 91 `tests/*.bats` files and 2,747 tests.
- `CLAUDE.md:9` says `make lint` runs `shellcheck` "on all `.sh` files". The `lint` target (`Makefile:69`) checks `bin/`, `lib/`, `scripts/*.sh` and `.githooks/`.

**Suggested path:**

Check the code again when you edit each statement and describe what the code does. Either give the current counts with the date or omit the numbers. Do not rename headings.

**Tests:** none. Only the documentation changes. `make gate` takes the docs-only path.

## Task 200: Correct stale claims in `docs/task-format.md`

**Class:** stale claim
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 2 (PR #222), 2026-09-23.

**Objective:**

Each statement below contradicts the code (lines checked on `origin/main` `c0e4d98`):

- Line 121 says "Gaps in numbering are allowed (1, 2, 5 — tasks 3 and 4 are skipped)." `_advance_task` (`lib/dispatch-helpers.sh`) moves to `task_number + 1`. `count_tasks` (`lib/tasks.sh`) counts headings. With tasks 1, 2 and 5, the pipeline would likely stop at task 3. Nobody ran the pipeline to verify this. This repo's own `tasks.md` depends on how the pipeline handles gaps.
- The "Previously Completed Tasks" section at line 134 tells users to keep a section of task summaries at the top of the task file. The coder prompt builds that section from `.autopilot/completed-summary.md` (`lib/coder.sh:74`, `lib/context.sh`).
- The fenced ambiguity warning at lines 17-20 shows two lines. `detect_tasks_file` in `lib/tasks.sh` prints one line.
- Line 191 says the contents of the context files "are joined, separated by `---`". `_build_context_section` (`lib/coder.sh:112`) lists the file paths. The report did not trace the session-cache path.

**Suggested path:**

First test how the pending handler handles gaps in task numbers. Use a task file with tasks 1, 2 and 5 and run the handler past task 2. Document the observed behavior. Revise the other three statements to describe what the code does.

**Tests:** a new case in `tests/test_task_parsing.bats` or the dispatcher tests for the 1, 2, 5 task file; otherwise a documentation change.

## Task 201: Correct stale claims in `docs/architecture.md`

**Class:** stale claim
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 2 (PR #222), 2026-09-23.

**Objective:**

Each statement below contradicts the code (lines checked on `origin/main` `c0e4d98`):

- Line 119 says the lint and test Stop hooks "run after every edit". `lib/hooks.sh` installs them as Claude Code Stop hooks, which run when the agent stops.
- Line 283 says "at most two Claude processes run at the same time (one coder or fixer, one reviewer)". The reviewer runs its personas in parallel. `AUTOPILOT_REVIEWERS` lists 5 personas by default (`lib/config.sh:181`).
- Lines 17, 587 and 655 say `autopilot-doctor` runs 11 checks. `bin/autopilot-doctor` defines 18 `_check_*` functions. Some may be helpers. The report did not count the checks that run.

**Suggested path:**

Revise each statement to describe what the code does. Count the checks that `bin/autopilot-doctor` runs and update the numbered list at lines 589-599 to match.

**Tests:** none. Only the documentation changes.

## Task 202: Correct stale claims in `docs/getting-started.md`, `docs/configuration.md` and `docs/autopilot-plan.md`

**Class:** stale claim
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 2 (PR #222), 2026-09-23.

**Objective:**

Each statement below contradicts the code (lines checked on `origin/main` `c0e4d98`):

- `docs/getting-started.md:423`, `:426`, `:444`, `:450` and `:453` use `autopilot doctor` and `autopilot live-test …`. There is no `autopilot` binary. The entry points are `autopilot-doctor` and `autopilot-live-test`.
- `docs/getting-started.md:82` lists 7 binaries that `make install` links. `make install` links every binary matching `bin/autopilot-*` (`Makefile:91-99`). `bin/` contains 8 matching binaries, including `autopilot-live-test`.
- `docs/configuration.md:125` says the Stop hooks "run lint and tests after every edit". They run when the agent stops.
- `docs/autopilot-plan.md:458` describes the Stop hooks as "real-time edit validation".
- The fenced config block at `docs/autopilot-plan.md:206` still specifies `AUTOPILOT_MAX_NETWORK_RETRIES=20`. The default has been 100 (`lib/config.sh`) since Task 161. The pass 2 rewrite corrected the prose and left the fenced block unchanged.

**Suggested path:**

Revise each statement to describe what the code does. `docs/autopilot-plan.md` is a historical plan. As `docs/writing-style.md` requires, strike through each disproved statement and add a dated correction. Do not delete the original statement.

**Tests:** none. Only the documentation changes.

## Task 203: Correct the return-value comment of `run_bats_two_phase`

**Class:** stale claim
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 3 (PR #223), 2026-09-23.

**Objective:**

`lib/twophase.sh:61` says `run_bats_two_phase` "Returns 0 on full pass, 1 on failure." Phase 2 returns bats' raw exit code (`return "$exit_code"`, line 142). Reported, not verified by running. Checked 2026-09-24: the two callers, `_run_test_gate_bats` (`lib/testgate.sh:271`) and `lib/postfix.sh:340`, treat any non-zero status as a failure, so the comment is wrong and the callers are not.

**Suggested path:**

Update the comment to describe the values the function returns on both paths.

**Tests:** none. Only the comment changes. `make lint` passes.

## Task 204: Put the section markers in `tests/test_start.bats` and `tests/test_testgate.bats` above the tests they name

**Class:** stale claim
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5c pass 3 (PR #223), 2026-09-23.

**Objective:**

The report found that each file has a section marker above the wrong tests, and gave no line. Pass 3 reverted its fix because the move also moved a blank line. Candidates found on `origin/main` `c0e4d98`, not confirmed as the ones the report meant:

- `tests/test_start.bats:136` `# --- Invalid project directory ---` is followed directly by another marker, and the nonexistent-directory test is at line 159.
- `tests/test_testgate.bats:108` `# --- Test Framework Detection: pytest ---` sits above `detect_test_cmd returns AUTOPILOT_TEST_CMD when set`.
- At `tests/test_testgate.bats:901`, another marker immediately follows `# --- _handle_test_gate_result logs failing tests ---`.

**Suggested path:**

Move each marker above the tests it names. Do not change any test name or body.

**Tests:** both files still pass, with the same test count.

## Task 205: Make the `_check_codex_reviewer` doctor tests test `bin/autopilot-doctor`

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lane 5b pass 0 (PR #219), 2026-09-23.

**Objective:**

`_define_doctor_check` in `tests/test_codex_reviewer.bats:476` defines its own `_check_codex_reviewer`, `_pass` and `_fail`. The tests named "doctor _check_codex_reviewer ..." (from line 498) run that copy, not the function in `bin/autopilot-doctor`. The report noted that the test "checks its own `command -v codex`". A change to the doctor function would not fail these tests.

**Suggested path:**

Run the function from `bin/autopilot-doctor` in these tests or rename them to say they test a copy.

**Tests:** `tests/test_codex_reviewer.bats`

- a deliberate change to `_check_codex_reviewer` in `bin/autopilot-doctor` makes at least one of these tests fail

## Task 206: Owner decision: `lib/merger.sh` squash-merges task PRs

**Class:** design question (needs the owner)
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lanes 5 and 5b pass 1 (PR #220), 2026-09-23.

**Objective:**

`lib/merger.sh:334` merges task PRs with `gh pr merge --squash --delete-branch`. The global engineering rules require regular merge commits and prohibit squash merges. `CLAUDE.md:49-50` documents squash merges as product behavior. The rollout lane was instructed to leave that behavior unchanged.

**Suggested path:**

The owner must decide whether to keep squash merges for autopilot task PRs or switch to merge commits. Do not change `lib/merger.sh` until the owner records the decision in this task.

**Tests:** `tests/test_merger.bats` after any change.

## Task 207: Owner decision: tool version pins and a main-branch gate watcher

**Class:** design question (needs the owner)
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lanes 5 and 5b pass 1 (PR #220), 2026-09-23.

**Objective:**

- `Makefile:6` and `scripts/doctor.sh:7` record a TODO: the repo pins no tool versions (bash, bats, parallel, jq, shellcheck, python3, git, gh), so `make doctor` checks only that each tool is present. On 2026-09-23 the Studio had bats 1.14.0 and shellcheck 0.11.0, and its only `bash` was `/bin/bash` 3.2.57.
- `Makefile:193` records a TODO: no report-only watcher re-runs the gate on each new `origin/main` commit.

**Suggested path:**

The owner must decide which tools and versions to pin and whether to build the watcher. Do not add pins or the watcher until the owner records the decision in this task.

**Tests:** `make doctor` and `make test-tooling` after any change.

## Task 208: Owner decision: details of the `make merge` and `make gate` output

**Class:** design question (needs the owner)
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, lanes 5b and 5c pass 1 (PR #220), 2026-09-23.

**Objective:**

Observed on the first real `make merge` runs, 2026-09-23:

- `scripts/merge.py:128-129` print "removed branch" before "removed worktree", but `cleanup_merged_worktree` removes the worktree first. Both lines are printed after both steps.
- The merge output does not print the merge commit SHA. The lane read it from `gh pr view`.
- `scripts/gate.sh:22` uses local time to name the log directory (`date +%Y%m%d-%H%M%S`, for example `20260923-200946`). The merge output and GitHub use UTC.
- When a stage fails, `scripts/gate.sh:37` prints the last 30 lines of its log. For `check`, which runs `lint` and `test` in parallel (`Makefile:37-40`), those lines are bats output, and the lint findings are earlier in the full log.

**Suggested path:**

Needs the owner's decision on which of these to change. These scripts are ported from the llm-reliability-benchmark template, so a change may belong there first. Nobody changes them until the owner records the decision in this task.

**Tests:** `make test-tooling` after any change.

## Task 209: Strike through the draft-PR retry claim in `docs/architecture.md`

**Class:** stale claim
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Pass 4: double check" (PR #229), 2026-09-24.

**Objective:**

`docs/architecture.md:97` says: "If the push or the PR creation fails, the step is retried once after a 5-second delay." Task 143 (#171, 2026-03-13) removed that retry. `_push_and_create_draft_pr` (`lib/dispatch-helpers.sh:682`) makes one attempt through `_push_branch_once` and `_create_draft_pr_once`. If either step fails, it clears `pr_number` and returns, and `_pipeline_push_and_create_pr` (`lib/dispatch-helpers.sh:799`) creates the PR after the coder. The pass 2 rewrite (#222) kept the claim. Task 201 lists other stale claims in this file and does not include this one. Checked 2026-09-24 by reading the code on `origin/main` `471c3cd`.

**Suggested path:**

Strike the sentence through and add a dated correction that states the single attempt and the PR creation after the coder, as `docs/writing-style.md` requires for a disproved claim. Resolved when the paragraph no longer states the retry as current behavior.

**Tests:** none. Only the documentation changes. `make doc-refs-check` passes.

## Task 210: Fix the `~/.local/bin` plist PATH test, which passes without its mock `claude`

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Pass 4: double check" (PR #229), 2026-09-24.

**Objective:**

`tests/test_deploy_smoke.bats:125`, "deploy: dispatcher plist PATH includes ~/.local/bin", puts a mock `claude` in `.local/bin` under the test's `HOME` and asserts that the generated dispatcher plist contains that directory. The directory is a static PATH entry in `plists/com.autopilot.agent.plist:26` since Task 39 (#43, 2026-03-06), and `_build_claude_path_entries` (`bin/autopilot-schedule:119`) adds nothing for a claude directory that is already in its static list (line 123). So the assertion holds whether or not the mock is there, and whatever `_build_claude_path_entries` returns. The report says the test may no longer test what its name says. Reported from reading the code, not verified by running: nobody has run the test without the mock. Checked again 2026-09-24 by reading the code on `origin/main` `471c3cd`.

**Suggested path:**

First run the test without the mock `claude` and record whether it passes. Resolved when either the test puts the mock `claude` in a directory outside the static list and asserts that the plist PATH contains that directory, or the mock is removed and the test's name and comment say that it checks the static template entry.

**Tests:** `tests/test_deploy_smoke.bats`

- the test fails when `_build_claude_path_entries` stops adding the claude directory, or it is named for the static entry it checks

## Task 211: Make the bare `[[ ]]` and `! cmd` checks in the bats tests fail when false

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

The suite runs under `/bin/bash` 3.2.57, the only bash on the Studio (task 207). There, a false `[[ ... ]]` or a `! cmd` does not fail a bats test unless it is the test's last command or the last command of a subshell. Verified 2026-09-24 with bats 1.14.0:

- A test with `[[ 1 -eq 2 ]]` or `! true` followed by `true` passes. The same test with `[ 1 -eq 2 ]` fails.
- A false `[[ ]]` that is not the last command of a subshell, or that ends an `if` body, a `for` loop body or a `{ }` group in the middle of a test, does not fail the test. A subshell whose last command is a false `[[ ]]` does.
- `tests/test_smoke.bats:242` checks that `timer_start` is a function. After the test sources every `lib/*.sh` file, `type -t timer_start` prints nothing. `lib/timer.sh` defines `_timer_start`. The test "functions: key public functions are callable after sourcing all libs" still passes.
- `tests/test_claude_edge.bats` "_log_agent_result logs INFO on exit code 0" still passes when line 64 compares the log with a string it does not contain.

On `origin/main` `50ce991`, 304 tests in 56 files have 513 such lines: 452 in the test body, 60 inside a subshell and not its last command, and 1 in a loop. 495 are `[[ ]]` lines and 18 are `!` lines. The scan counts full-line checks outside heredocs and outside functions defined in a test; a check on a line with other commands is not counted. Lines per file: `test_claude_edge.bats` (7), `test_claude.bats` (30), `test_coder_retry.bats` (6), `test_coder.bats` (14), `test_config.bats` (5), `test_context.bats` (1), `test_deploy_smoke.bats` (1), `test_diagnose.bats` (4), `test_dispatch_handlers.bats` (13), `test_dispatch_helpers.bats` (1), `test_dispatcher_cycle.bats` (4), `test_doctor.bats` (14), `test_git_ops_pr.bats` (16), `test_git_ops.bats` (2), `test_hooks.bats` (5), `test_init.bats` (18), `test_install.bats` (28), `test_integration.bats` (9), `test_launchd_generate.bats` (12), `test_launchd_install.bats` (13), `test_launchd_template.bats` (1), `test_live_test_doctor.bats` (7), `test_live_test_report.bats` (13), `test_live_test_run.bats` (4), `test_locks.bats` (2), `test_merger.bats` (2), `test_metrics.bats` (11), `test_mock_harness.bats` (8), `test_perf_summary.bats` (24), `test_pr_comments.bats` (38), `test_pr_title.bats` (7), `test_pre_merge_tests.bats` (4), `test_preflight_launchd.bats` (5), `test_preflight.bats` (5), `test_ramdisk.bats` (5), `test_rebase_cycle.bats` (2), `test_review_args.bats` (6), `test_review_standalone.bats` (3), `test_reviewer.bats` (2), `test_self_update.bats` (6), `test_session_cache.bats` (10), `test_smoke.bats` (62), `test_spec_review_async.bats` (6), `test_spec_review.bats` (12), `test_start.bats` (4), `test_state.bats` (8), `test_status.bats` (12), `test_symlink_doctor.bats` (2), `test_symlink_init.bats` (3), `test_symlink_resolve.bats` (3), `test_symlink_scanner.bats` (2), `test_task_parsing.bats` (15), `test_testgate_edge.bats` (1), `test_testgate.bats` (7), `test_timer.bats` (4), `test_worktree_agents.bats` (4).

**Suggested path:**

Resolved when each of these lines fails its test when false. Verified 2026-09-24 to fail a test when it is not the last command: `[ ... ]`, `[[ ... ]] || false`, and `run ! cmd` (bats warns BW02 unless the file calls `bats_require_minimum_version 1.5.0`). A gate check that refuses the pattern keeps it from coming back; devops `scripts/check-bats-assertions` is an example. Change no test name.

**Tests:** the full bats suite passes with the same test count. In the PR, list each test that failed after you converted its check and describe the fix.

## Task 212: Make the weak tests in `test_claude.bats`, `test_claude_edge.bats` and `test_coder_retry.bats` check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass when the behavior its name states is broken. Read from the code on `origin/main` `50ce991`, not run, unless an entry says otherwise.

- `tests/test_claude.bats:1191` "_detect_new_session_file handles concurrent agents with separate snapshots": the name promises that two agents with separate snapshots each detect their own session. The asserts check that both result files are non-empty (1224-1225) and that both IDs start with `session-agent` (1227-1228). The test never compares the two IDs. From the code, the name may be false: `_detect_new_session_file` (`lib/claude.sh:611`) takes the first new file in glob order, and both snapshots list only `pre-existing.jsonl`, so both calls return `session-agent1-aaa`.
- `tests/test_claude_edge.bats:95` "_log_agent_result omits extra context when empty" says the log line has no context suffix. The assertions check that the log contains "Coder completed task 1" (100) and does not contain ", ," (102). If an empty context still added the `, ` suffix (`lib/claude.sh:430-432`), the line would end in "Coder completed task 1, " and pass both checks.
- `tests/test_claude_edge.bats:222` "_run_claude_and_extract cleans up its own temp files on success": the name promises that the function removes its temp files. The asserts check that a direct `run_claude` call creates a file (242) and that `_run_claude_and_extract` returns "cleanup test" (248). Nothing checks that the output and `.err` files that `_run_claude_and_extract` creates are removed (`rm -f` at `lib/claude.sh:538`).
- `tests/test_coder_retry.bats:171` "handle_pending: retry 0 deletes stale branch": the only assertion (201) checks that the log contains "Stale" or "Deleted". `_handle_branch_reset` logs "Stale branch found for task 1 — resetting" (`lib/dispatch-handlers.sh:147-148`) before it calls `delete_task_branch` (149). The test creates the stale branch from main with no commit of its own, so it cannot tell whether the code deleted and recreated the branch or kept the old one.
- `tests/test_coder_retry.bats:398` "phase boundary: retry 2 is Phase A, retry 3 is Phase B": the test calls no autopilot function. It evaluates its own copy of the range check on literals, `[[ 2 -ge 1 && 2 -le 2 ]]` (402) and `[[ 3 -ge 1 && 3 -le 2 ]]` (409). Changes to the check in `_handle_pending` (`lib/dispatch-handlers.sh:274`) or `build_coder_prompt` (`lib/coder.sh:81`) cannot make this test fail.
- `tests/test_coder_retry.bats:417` "retry_or_diagnose: saves hints before incrementing retry": after the call, the test checks that the hints file exists (424) and that retry_count is 1 (429). It does not check that `_save_coder_retry_hints` (`lib/dispatch-helpers.sh:395`) runs before `increment_retry` (398). The section marker at line 415 states the same order as the test name.

**Suggested path:**

Each test above must fail if the behavior its name describes breaks. Otherwise, rename the test to state what it checks. Change no other test.

- `test_claude.bats:1191`: check the ID each call returns. For example, assert that the two IDs differ. If the assertion fails, state in the PR whether you changed the test name or `_detect_new_session_file`.
- `test_claude_edge.bats:95`: assert that the log line ends with "Coder completed task 1".
- `test_claude_edge.bats:222`: set TMPDIR to an empty directory for the `_run_claude_and_extract` call and assert that no `autopilot-claude.*` file remains there. `run_claude` creates its output file with `mktemp "${TMPDIR:-/tmp}/autopilot-claude.XXXXXX"` (`lib/claude.sh:480`). Alternatively, rename the test to state what it checks.
- `test_coder_retry.bats:171`: give the stale branch a commit and assert that the commit is gone after the call, or assert the "Deleted local branch: autopilot/task-1" log line (`lib/git-ops.sh:274`).
- `test_coder_retry.bats:398`: call `_handle_pending` with retry_count 2 and 3 on an existing task branch and assert that the branch is kept and reset, or delete the test: the tests at 244 ("handle_pending: retry 2 preserves existing branch") and 275 ("handle_pending: retry 3 deletes branch and starts fresh") run `_handle_pending` on both sides of the boundary.
- `test_coder_retry.bats:417`: replace `_save_coder_retry_hints` with a stub that records retry_count when it is called and assert that it recorded 0, or a name that states the two outcomes.

**Tests:** `tests/test_claude.bats`, `tests/test_claude_edge.bats`, `tests/test_coder_retry.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 213: Make the weak tests in the codex, concurrent gate, config, context, diagnose and diff-reduction test files check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even if the behavior its name describes breaks. Unless an entry says otherwise, these findings come from reading the code at `origin/main` `50ce991` without running the tests.

- `tests/test_codex_reviewer.bats:148` "extract_codex_findings returns findings above threshold as TSV": the test checks that the output contains "Bug in loop" and "src/main.sh" (175-176) and excludes "Style issue" (179-181). It does not check that tabs separate the fields title, body, file_path and line_start (`lib/codex-reviewer.sh:131-133`).
- `tests/test_codex_reviewer.bats:285` "run_codex_review cleans up temp files on failure": the only assertion (302) checks that stdout is empty. The test does not check that `rm -f "$output_file" "$error_file"` at `lib/codex-reviewer.sh:113` removes the files.
- `tests/test_concurrent_gate.bats:16` "coder result: background test gate runs concurrently — always pr_open": the name promises that the test gate runs concurrently and that the status is pr_open in every case. The test replaces `run_test_gate_background` with a function that writes a marker file and returns, and runs one scenario. The asserts check the status pr_open (32) and the marker file (35). Nothing runs concurrently.
- `tests/test_config.bats:429` "log_effective_config lists per-step model vars in the standard loop": the name promises the per-step model variables. The checks are that the output contains `AUTOPILOT_REVIEWER_MODELS=security=sonnet` (437) and has no "Per-step model overrides:" section (438). `AUTOPILOT_FIXER_MODEL`, `AUTOPILOT_MERGER_MODEL` and `AUTOPILOT_REVIEWER_MODEL` (`lib/config.sh:22-24`) are not checked in the output by this or any other `log_effective_config` test; the next test checks `AUTOPILOT_CODER_MODEL=(empty)`.
- `tests/test_context.bats:189` "_append_summary appends to existing file with blank separator": the test checks that the file contains both entries (196-197) and has at least 3 lines (201). It does not check that the line between the entries is blank (`printf '\n%s\n'` at `lib/context.sh:117`).
- `tests/test_context.bats:216` "_append_summary acquires and releases summary lock": the name promises that the lock is taken and released. The only assert (221) checks that `.autopilot/locks/summary.lock` does not exist after the call, which also holds when `acquire_lock` (`lib/context.sh:109`) is never called.
- `tests/test_context.bats:604` "_run_claude_and_extract cleans up its own temp files": the name promises that no temp file is left. The asserts check that a direct `run_claude` call creates a file (610) and that `_run_claude_and_extract` returns the mocked text (616). Nothing checks that the files `_run_claude_and_extract` creates are removed.
- `tests/test_context.bats:671` "integration: MAX_SUMMARY_ENTRY_LINES and MAX_SUMMARY_LINES are independent": the test writes entries with `_append_summary`, which does not read `AUTOPILOT_MAX_SUMMARY_ENTRY_LINES` (`lib/context.sh:99`). Only `generate_task_summary` reads that variable (`lib/context.sh:162`). The only assertion (683) checks that the output of `read_completed_summary` contains "truncated".
- `tests/test_diagnose.bats:321` "_save_diagnosis creates logs dir if missing": the name promises that a missing logs directory is created. The test runs `mkdir -p "${fresh_dir}/.autopilot/logs"` (323) before the call, so the directory is never missing. The assert (328) checks that the diagnosis file exists.
- `tests/test_diff_reduction_dispatch.bats:92` "fixed with diff reduction: diff still oversized retries diff-reduction": the name promises the diff-reduction retry path. The only assert (107) checks the status pr_open. The under-limit path also sets pr_open (`lib/dispatch-handlers.sh:927`), as the retry path does (917), so the test cannot tell them apart.

**Suggested path:**

Each test above must fail if the behavior its name describes breaks. Otherwise, rename the test to state what it checks. Change no other test.

- `test_codex_reviewer.bats:148`: assert that the output contains the tab-separated line for the high-confidence finding, or remove "as TSV" from the test name.
- `test_codex_reviewer.bats:285`: set TMPDIR to an empty directory for the call and assert that no `autopilot-codex-review.*` file is left in it (`mktemp` at `lib/codex-reviewer.sh:94`).
- `test_concurrent_gate.bats:16`: rename the test to state that `_handle_coder_result` calls `run_test_gate_background` and sets pr_open, or check the status while the test gate is still running.
- `test_config.bats:429`: assert that the output includes each per-step variable in `lib/config.sh:21-25`, or rename the test to identify the one variable it checks.
- `test_context.bats:189`: assert that line 2 of the summary file is empty.
- `test_context.bats:216`: record calls to `acquire_lock` and `release_lock` for "summary" and assert that both functions ran. Alternatively, rename the test to state that the lock file is absent after the append.
- `test_context.bats:604`: set TMPDIR to an empty directory for the `_run_claude_and_extract` call and assert that no `autopilot-claude.*` file is left in it.
- `test_context.bats:671`: use `generate_task_summary` to write the entries. Include an entry longer than `AUTOPILOT_MAX_SUMMARY_ENTRY_LINES` and assert that both limits apply. Alternatively, rename the test to state that it checks the read limit.
- `test_diagnose.bats:321`: remove the `mkdir -p` at line 323, so the logs directory does not exist before the call.
- `test_diff_reduction_dispatch.bats:92`: also assert that `diff_reduction_active` is still "true" and `diff_reduction_retry_count` is still 1. The under-limit path clears both (`lib/dispatch-handlers.sh:925-926`).

**Tests:** `tests/test_codex_reviewer.bats`, `tests/test_concurrent_gate.bats`, `tests/test_config.bats`, `tests/test_context.bats`, `tests/test_diagnose.bats`, `tests/test_diff_reduction_dispatch.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 214: Make the weak tests in `test_dispatch_handlers.bats` and `test_dispatch_helpers.bats` check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even if the behavior its name describes breaks. Unless an entry says otherwise, these findings come from reading the code at `origin/main` `50ce991` without running the tests.

- `tests/test_dispatch_handlers.bats:54` "session summary is posted after successful merge": the name promises a post after a merge. The test calls `post_session_summary_comment` directly and checks the body passed to its `post_pr_comment` mock (61-64). Its caller, `_finalize_merged_task` (`lib/dispatch-helpers.sh:82`, call at 129), is not run.
- `tests/test_dispatch_handlers.bats:69` "missing session files produce no comment", `:75` "malformed JSON files are skipped gracefully" and `:85` "JSON without session_id is skipped": each test checks only status 0 (72, 82, 91). None mocks `post_pr_comment`. `post_session_summary_comment` returns 0 when it builds no comment (`lib/pr-comments.sh:361-365`) and when posting fails (367-371). The status cannot show whether the function posted a comment or skipped a file.
- `tests/test_dispatch_handlers.bats:96` "comment failure logs warning but returns success": the only assertion (102) checks status 0. The test does not check for the WARNING "Failed to post session summary comment on PR #42 — non-fatal" (`lib/pr-comments.sh:368-369`).
- `tests/test_dispatch_helpers.bats:327` "handle_completed is a no-op that succeeds": the only assertion (331) checks status 0. `_handle_completed` (`lib/dispatch-helpers.sh:267`) runs `_maybe_pull_idle_repo` (271), reads the tasks file, and sets the status to pending when it finds new tasks (319). It returns 0 on each of these paths.
- `tests/test_dispatch_helpers.bats:532` "idle pull: failure logs WARNING and does not crash": the name promises a WARNING. The grep (547) matches the message text "Idle pull: git pull failed" at any level; `log_msg` writes the level as `[WARNING]` before the message (`lib/state.sh:212`), and the test does not match it. The message is logged at `lib/dispatch-helpers.sh:259`.
- `tests/test_dispatch_helpers.bats:617` "idle pull: only called from _handle_completed (structural)": the name promises a single caller. The asserts check that exactly one `lib/dispatch-*.sh` file names `_maybe_pull_idle_repo` and that it is `dispatch-helpers.sh` (625-626). A second call inside `dispatch-helpers.sh`, or in a file outside `lib/dispatch-*.sh`, still passes. The one call today is at `lib/dispatch-helpers.sh:271`, in `_handle_completed`.
- `tests/test_dispatch_helpers.bats:629` "draft PR: single attempt does not block with sleep delays": both `push_branch` and `create_draft_pr` succeed, so the test never runs a failure path. Code that retries only after a failure would also produce call counts of 1 (652-653). The `sleep` mock prints SLEEP_CALLED to stderr (357), but the test does not check for it.

**Suggested path:**

Each test above must fail if the behavior its name describes breaks. Otherwise, rename the test to state what it checks. Change no other test.

- `test_dispatch_handlers.bats:54`: run the merged finalization with the capture mock and assert the body, or a name that states that it checks the comment body.
- `test_dispatch_handlers.bats:69`, `:75`, `:85`: mock `post_pr_comment` to record calls and assert that it was not called.
- `test_dispatch_handlers.bats:96`: assert the "Failed to post session summary comment on PR #42" line in pipeline.log.
- `test_dispatch_helpers.bats:327`: assert that status and current_task are unchanged after the call, or rename the test to state only the exit status.
- `test_dispatch_helpers.bats:532`: match "[WARNING] Idle pull: git pull failed".
- `test_dispatch_helpers.bats:617`: assert that the single call site is inside `_handle_completed`, or a name that states the file check.
- `test_dispatch_helpers.bats:629`: make `push_branch` fail and assert one push call and no create call, or make `create_draft_pr` fail and assert one create call; in both, run the call under `run` and assert that the output has no SLEEP_CALLED.

**Tests:** `tests/test_dispatch_handlers.bats`, `tests/test_dispatch_helpers.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 215: Make the weak dispatcher tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even if the behavior its name describes breaks. Unless an entry says otherwise, these findings come from reading the code at `origin/main` `50ce991` without running the tests.

- `tests/test_dispatcher_cycle.bats:170` "cycle: stale branch deleted and recreated on pending": the test creates the stale branch from main with no commit of its own (175). It checks that the status is pr_open (195) and that the current branch is autopilot/task-1 (200). Both checks would pass if `_handle_pending` kept the stale branch at retry 0 by calling `_handle_branch_preserve` (lib/dispatch-handlers.sh:78) instead of `_handle_branch_reset` (:129).
- `tests/test_dispatcher_pending.bats:84` "pending: stale branch gets deleted": the name promises the deletion. The stale branch is created from main with no commit of its own (88-89), and the only assert is the status pr_open (96). A kept branch gives the same status, for the reason in the entry above.
- `tests/test_dispatcher_cycle.bats:342` "cycle: full cycle with metrics CSV row": the name promises a full cycle. The test starts in merged and runs one `dispatch_tick` (357). It checks that metrics.csv exists (361), that a line starts with "1," (368, a `grep` in an assignment) and that this line contains "42" (371).
- `tests/test_dispatcher_handlers.bats:54` "test_fixing: exhausted test fix retries with max main retries triggers diagnosis": the `run_diagnosis` mock returns 0 (63), but the test never checks that it ran. The test checks that the status is pending and current_task is 2 (68-69). The call at lib/dispatch-helpers.sh:479 logs a failed diagnosis and continues (`|| { log_msg ... }`), so the test would pass if the code advanced without calling `run_diagnosis`.
- `tests/test_dispatcher_integration.bats:74` "retry: max retries triggers diagnosis and advances task": same mock, not checked (80). Asserts current_task 2 only (88).
- `tests/test_dispatcher_integration.bats:91` "retry: max retries on last task goes to pending (next tick completes)": same mock, not checked (97). Asserts the status pending and current_task 4 (103-104). No second tick runs, so "next tick completes" is not checked either.
- `tests/test_dispatcher_integration.bats:321` "merger error: retry_count >= max triggers diagnosis and advances task": same mock, not checked (332). Asserts the status pending, current_task 2 and retry_count 0 (338-340).
- `tests/test_dispatcher_integration.bats:343` "implementing crash recovery: retry_count >= max triggers diagnosis": same mock, not checked (349). Asserts the status pending, current_task 3 and retry_count 0 (355-357).
- `tests/test_dispatcher_integration.bats:360` "fixing crash recovery: retry_count >= max triggers diagnosis": same mock, not checked (365). Asserts the status pending, current_task 2 and retry_count 0 (371-373).
- `tests/test_dispatcher_integration.bats:376` "merging crash recovery: retry_count >= max triggers diagnosis": same mock, not checked (382). Asserts the status pending, current_task 2 and retry_count 0 (388-390).
- `tests/test_dispatcher_integration.bats:279` "fixer result: postfix fail with exhausted retries triggers diagnosis": the name promises the diagnosis. retry_count is 0 with AUTOPILOT_MAX_RETRIES=5 (285, 287), so `_retry_or_diagnose` (lib/dispatch-helpers.sh:367) increments the count and sets fixed, and no diagnosis runs. The asserts check the status fixed and retry_count 1 (295-296).
- `tests/test_dispatcher_handlers.bats:147` "reviewed: issues found spawns fixer": the name promises a fixer run. The only assert is the status fixed (163). The `run_fixer` mock (156) records nothing, and the clean-review test at :135 also ends in fixed (144).
- `tests/test_dispatcher_handlers.bats:276` "merged: pull failure is non-fatal": the file's `setup` copies the nogit template (`_init_test_from_template_nogit`, line 14), so the project directory has no .git directory. `git checkout` in `_pull_main_after_merge` fails first (lib/dispatch-helpers.sh:171). The pull at :177 never runs. The test checks that the status is pending and current_task is 2 (287-288).
- `tests/test_dispatcher_handlers.bats:315` "pull_main_after_merge: pull failure is non-fatal": same setup, so the checkout fails and the pull never runs. The test repeats :307 "pull_main_after_merge: checkout failure is non-fatal". It asserts status 0 only (318).
- `tests/test_dispatcher_handlers.bats:488` "pr_open: reopens closed PR and continues normally": the test replaces `_ensure_pr_open` with a mock that returns 0 (493), the result for an open PR. The test never uses a closed PR or reopens one. It checks that the status is pr_open (498).
- `tests/test_dispatcher_handlers.bats:569` "ensure_pr_open: detects draft PR and converts to ready": the test has no assertion. The `_convert_draft_to_ready` mock sets `convert_called` (576), but nothing reads it. The last command, `_ensure_pr_open` (578), returns 0 whether or not its draft branch (lib/dispatch-handlers.sh:1269-1275) runs.
- `tests/test_dispatcher_integration.bats:118` "merger result: REJECT goes to reviewed with hints": the only assertion checks that the status is reviewed (124). The REJECT branch of `_handle_merger_result` (lib/dispatch-handlers.sh:1084-1088) logs a WARNING and sets the status to reviewed. It writes no hints. `run_merger` writes the hints (lib/merger.sh:542), but the test never calls it.
- `tests/test_dispatcher_pending.bats:13` "quick guard: exits 0 when PAUSE file exists": the test does not call `check_quick_guards` (lib/entry-common.sh:116) or bin/autopilot-dispatch. It checks the file with `[[ -f ]]` (17). It creates an empty PAUSE file, which `check_quick_guards` treats as a soft pause and lets through (lib/entry-common.sh:122-131); only a non-empty PAUSE file makes it return 1, and bin/autopilot-dispatch then exits 0 at line 48.
- `tests/test_dispatcher_pending.bats:20` "quick guard: exits 0 when lock held by live PID": does not call `check_quick_guards`. It runs `ps -p` on its own PID (27).
- `tests/test_dispatcher_pending.bats:30` "quick guard: proceeds when lock held by dead PID": does not call `check_quick_guards`. It runs `! ps -p 99999` (37).
- `tests/test_dispatcher_pending.bats:158` "coder result: non-zero exit retries immediately without checking PR": the name promises that the non-zero path skips the PR check. The asserts check the status pending and retry_count 1 (164-165). The branch has no commits, so exit 0 gives the same state through the "No commits after coder" branch (lib/dispatch-handlers.sh:374-379), and no mock records a PR check.

**Suggested path:**

Each test above must fail if the behavior its name describes breaks. Otherwise, rename the test to state what it checks. Change no other test.

- `test_dispatcher_cycle.bats:170` and `test_dispatcher_pending.bats:84`: commit on the stale branch before the call and assert that this commit is not on the new autopilot/task-1 branch, or assert the "Deleted local branch: autopilot/task-1" log line (lib/git-ops.sh:274).
- `test_dispatcher_cycle.bats:342`: rename the test to state that it runs one tick from merged and checks the metrics row, or run the cycle from pending.
- `test_dispatcher_handlers.bats:54` and `test_dispatcher_integration.bats:74`, `:91`, `:321`, `:343`, `:360`, `:376`: make the `run_diagnosis` mock write a marker file and assert that the file exists. For `:91`, also run the next tick and assert that the status is completed, or drop "(next tick completes)" from the name.
- `test_dispatcher_integration.bats:279`: set retry_count to AUTOPILOT_MAX_RETRIES and assert the diagnosis with a recording mock, or a name that states the retry path (status fixed, retry_count 1).
- `test_dispatcher_handlers.bats:147`: make the `run_fixer` mock write a marker file and assert that the file exists.
- `test_dispatcher_handlers.bats:276` and `:315`: add a .git directory with `_add_git_to_test_dir` (tests/helpers/test_template.bash:201) and set origin to an unreachable address. Assert that the log contains the "Failed to pull" WARNING line. Alternatively, rename the tests to state that the checkout fails.
- `test_dispatcher_handlers.bats:488`: restore the real `_ensure_pr_open` with `_restore_real_ensure_pr_open`. Run it with `_mock_gh_pr_state "CLOSED"` and assert that the log contains "Successfully reopened PR #42" (lib/dispatch-handlers.sh:1261). Alternatively, rename the test to describe the case where `_ensure_pr_open` returns 0.
- `test_dispatcher_handlers.bats:569`: assert `[ "$convert_called" = "true" ]` after the call.
- `test_dispatcher_integration.bats:118`: a name without "with hints", or a test through `run_merger` that asserts the diagnosis-hints-task-1.md file.
- `test_dispatcher_pending.bats:13`, `:20`, `:30`: call `check_quick_guards "$TEST_PROJECT_DIR" pipeline` and assert its status: 0 for an empty PAUSE file, 1 for a non-empty one, 1 for a lock held by a live PID, 0 for a lock held by a dead PID.
- `test_dispatcher_pending.bats:158`: assert that the log contains the WARNING "Coder exited with code 1 for task 1 — retrying" (lib/dispatch-handlers.sh:358). Alternatively, give the branch a commit and mock `detect_task_pr` to record calls. Assert that the mock recorded no calls.

**Tests:** `tests/test_dispatcher_cycle.bats`, `tests/test_dispatcher_handlers.bats`, `tests/test_dispatcher_integration.bats`, `tests/test_dispatcher_pending.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 216: Make the weak doctor, entry, fixer and git-ops tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even if the behavior its name describes breaks. Unless an entry says otherwise, these findings come from reading the code at `origin/main` `50ce991` without running the tests.

- `tests/test_doctor.bats:342` "doctor: md5 check passes in cached all-pass run": the name promises that the md5 check passed. The check (343) is `*"[PASS]"*"md5"*`, which matches any [PASS] line followed anywhere later by "md5". `_check_md5` runs near the end of bin/autopilot-doctor (line 565), so its FAIL line "[FAIL] Neither md5 nor md5sum found ..." (line 491) after any earlier [PASS] line also matches.
- `tests/test_doctor.bats:392` "doctor: reports FAIL when neither md5 nor md5sum is reachable": the name promises the FAIL line. When /sbin/md5 or /usr/bin/md5sum is executable, the test takes the PASS branch (404), because `_resolve_md5_cmd` (lib/hash.sh:12-24) falls back to those absolute paths; that branch uses the loose pattern of the entry above. On the Studio /sbin/md5 exists (checked with `ls`, 2026-09-24), so the FAIL branch (407) does not run there.
- `tests/test_doctor.bats:257` "doctor: warns when --dangerously-skip-permissions not set": the name promises the warning. The checks are "[WARN]" anywhere in the output (261, a bare mid-test `[[ ]]`, see task 211) and "dangerously-skip-permissions" anywhere (262). The PASS line "--dangerously-skip-permissions is set in AUTOPILOT_CLAUDE_FLAGS" (bin/autopilot-doctor:268) contains the second string, so the test passes without the warning.
- `tests/test_entry_common.bats:29` "resolve_project_dir resolves relative path to absolute": the input `$TEST_PROJECT_DIR` is already an absolute path, `$BATS_TEST_TMPDIR/project` (tests/helpers/test_template.bash:167). The assertion (32) checks only that the result starts with /.
- `tests/test_entry_common.bats:61` "resolve_lib_dir resolves relative script paths": the input `$BATS_TEST_DIRNAME/../bin/fake-script` is absolute. The assertion (64) accepts `*"/../lib"` or `*/lib`, so any result ending in /lib passes. `resolve_lib_dir` (lib/entry-common.sh:34-42) always returns "<absolute dir>/../lib".
- `tests/test_finalize_lock.bats:116` "merged: second tick sees status already changed after lock release": the name promises that the post-lock status guard in `_handle_merged` (lib/dispatch-helpers.sh:60-66) stops the second call. The asserts check current_task 2 and the status pending (138-139). `_advance_task` (lib/dispatch-helpers.sh:188) also refuses to advance from pending (192-197), so the asserts hold without the post-lock guard.
- `tests/test_fixer_diagnostics.bats:138` "backoff not applied when output has content": the test checks only that `rc` is 0 (144). `_fixer_empty_output_backoff` (lib/fixer-diagnostics.sh:91) always returns 0. The test neither stubs `sleep` nor records calls to it. It checks no log line.
- `tests/test_fixer_diagnostics.bats:110` "stderr preservation is no-op when stderr file missing": the only assertion checks status 0 (116). `_preserve_fixer_stderr` (lib/fixer-diagnostics.sh:70) returns 0 at line 76 when the .err file is missing. It also returns 0 after copying the file.
- `tests/test_fixer_failfast.bats:52` "fixer failfast: uses main retry budget not test_fix_retries": the test replaces `_retry_or_diagnose` with a stub that only sets the status to pending (57). It checks that test_fix_retries is still 0 (63). It never checks whether the stub ran or retry_count changed. The setup's stub writes a marker file (tests/test_fixer_failfast.bats:31-34), and the test at :41 checks that the file exists.
- `tests/test_fixer_run.bats:13` "run_fixer calls claude with review comments and returns output": the `gh` mock returns an empty JSON array (21), so there are no review comments. The test never checks what claude receives. It checks that the exit status is 0, that the output file exists and that the file contains "fixes applied" (35-40).
- `tests/test_fixer_run.bats:454` "retry count is not incremented for session-not-found failures": the name promises an unchanged retry count. The asserts check exit 0 (466) and 2 claude calls that are not the "echo ok" check (471); no retry counter is read.
- `tests/test_fixer_run.bats:521` "session ID parsing handles colons in session ID": the name promises that the session ID parsing handles colons. The test applies bash's `%:*` and `##*:` to a local string (523-525) and calls no autopilot code. The same expansions are at lib/fixer.sh:364-365, and a change there would not fail this test.
- `tests/test_git_ops.bats:57` "create_task_branch branches from target branch": the name promises that the branch starts at the target branch. HEAD is already main when `create_task_branch` runs (the new commit is made on main at 60-62), so the assert that HEAD equals main's SHA (69) holds whether the branch starts at the target or at HEAD.
- `tests/test_git_ops_edge.bats:140` "_extract_pr_title falls back to oldest commit on branch": the branch has one commit (142-145), so the oldest and newest commits have the same subject. The assertion at 149 cannot distinguish them.

**Suggested path:**

Each test above must fail if the behavior its name describes breaks. Otherwise, rename the test to state what it checks. Change no other test.

- `test_doctor.bats:342`: match "[PASS] md5 tool found" (bin/autopilot-doctor:489).
- `test_doctor.bats:392`: make both absolute paths unavailable to `_resolve_md5_cmd` in the test setup and assert that the output contains the FAIL line. Alternatively, rename the test to state that it checks the absolute-path fallback.
- `test_doctor.bats:257`: match "[WARN] AUTOPILOT_CLAUDE_FLAGS does not include --dangerously-skip-permissions" (bin/autopilot-doctor:264).
- `test_entry_common.bats:29`: `cd` to the parent of the project directory, pass the relative name `project`, and assert the absolute result.
- `test_entry_common.bats:61`: `cd` to the repository root, pass `bin/fake-script`, and assert the exact result.
- `test_finalize_lock.bats:116`: assert the log line "Status already changed to pending — skipping duplicate finalize" (lib/dispatch-helpers.sh:63).
- `test_fixer_diagnostics.bats:138`: stub `sleep` to record calls. Assert that the stub recorded no calls and that the log contains no "Fixer empty output" line.
- `test_fixer_diagnostics.bats:110`: also assert that fixer-task-11-stderr.log does not exist and that no "stderr preserved" line is logged.
- `test_fixer_failfast.bats:52`: make the `_retry_or_diagnose` stub write a marker file as the setup's stub does. Assert that the file exists.
- `test_fixer_run.bats:13`: make the `gh` mock return a review comment and assert that it reaches claude's prompt, or a name that says it returns claude's output.
- `test_fixer_run.bats:454`: assert that `get_retry_count` returns the same value before and after the call, or rename the test to state that the call exits with status 0 and reruns once from a cold start.
- `test_fixer_run.bats:521`: go through `run_fixer` with a session ID that contains colons (resume enabled) and assert `--resume` with the full ID, or a name that says it tests the bash expansions.
- `test_git_ops.bats:57`: check out a different commit before calling `create_task_branch`, then assert that the new branch points to the same commit as main.
- `test_git_ops_edge.bats:140`: add a second commit on the branch and assert the first commit's subject.

**Tests:** `tests/test_doctor.bats`, `tests/test_entry_common.bats`, `tests/test_finalize_lock.bats`, `tests/test_fixer_diagnostics.bats`, `tests/test_fixer_failfast.bats`, `tests/test_fixer_run.bats`, `tests/test_git_ops.bats`, `tests/test_git_ops_edge.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 217: Make the weak git-ops, hooks, init and install tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even when the behavior described in its name is broken. Unless an entry says otherwise, the findings come from reading the code at `origin/main` `50ce991` without running the tests.

- `tests/test_git_ops_pr.bats:28` "commit_changes returns 0 with warning when no changes": the name promises the no-changes path, which returns 0 and logs a warning. The only assert is `[ "$status" -eq 0 ]` (line 30). The per-test project is a copy of the git template, whose `.autopilot/state.json` is written after the template's only commit and is untracked (`_build_global_template`, `tests/helpers/test_template.bash:110-134`; `.git/info` is removed and there is no `.gitignore`). `commit_changes` runs `git add -A` (`lib/git-ops.sh:394`), which stages that file, so the "No changes to commit" branch (`lib/git-ops.sh:400-402`) is not reached: the function commits "empty commit" and returns 0. Checked 2026-09-24 with plain git in a temp directory: a repo with one commit, `.git/info` removed and an untracked `.autopilot/state.json` gives exit 1 from `git add -A; git diff --cached --quiet`.
- `tests/test_hooks.bats:228` "_build_push_command reports failure on stderr": the test checks only that the command string contains `push failed` (line 232) and `true` (line 233). It does not check the `>&2` redirection (`lib/hooks.sh:161`).
- `tests/test_hooks.bats:645` "run_bats_two_phase with failing cache rejects fast (phase 1 fails)": the name promises that phase 2 does not run after a phase 1 failure. The asserts check status 1 (line 677) and `not ok` in the output (line 678). The mock `bats` records no calls, and nothing checks that the phase 2 mock output `ok 1 test passes` is absent, so code that also ran phase 2 and still returned 1 would pass.
- `tests/test_hooks.bats:449` "install then remove is idempotent": the test calls `install_hooks` and `remove_hooks` once each. It then checks that `hooks_installed` returns 1 (line 459) and `.user_setting` is 42 (line 464). It never repeats either operation or compares the file with the original.
- `tests/test_git_ops_worktree.bats:83` "worktree: main working tree is not affected by create" and `tests/test_git_ops_worktree.bats:225` "worktree: delete_task_branch does not affect main working tree": each test checks only that `git rev-parse --abbrev-ref HEAD` returns the same branch name before and after the operation (lines 93 and 236). Neither test checks HEAD's commit or uncommitted changes.
- `tests/test_install.bats:108` "check-deps: fails when git is missing", `:117` "check-deps: fails when jq is missing", `:126` "check-deps: fails when gh is missing", `:135` "check-deps: fails when claude is missing" and `:155` "check-deps: reports multiple missing deps at once": each test runs `scripts/check-deps.sh` with `PATH="$MOCK_BIN:/usr/bin:/bin"`. The script checks every name in `_PREFLIGHT_DEPS` (`lib/preflight.sh:23`: git jq gh timeout parallel). The tests do not mock `parallel`, and neither `/usr/bin` nor `/bin` contains it. Every run therefore exits with a non-zero status and prints a `MISSING` line for parallel, regardless of which other dependencies are missing. The first four tests check `*"<name>"*` and `*"MISSING"*` separately. A line reporting that the script found the dependency and a line reporting that parallel is `MISSING` satisfy both checks. On the Studio, `/usr/bin/git` and `/usr/bin/jq` exist (checked with `ls`, 2026-09-24). The script finds git and jq in their respective tests, but both tests pass because parallel is missing. In `:155`, `*"jq"*"MISSING"*` (line 162) matches the line reporting that the script found jq followed by a later `MISSING` line. The timeout test (`:144`) is unaffected because the output contains `macOS` and `brew install coreutils` only when timeout is missing.
- `tests/test_install.bats:208` "install: re-running install updates existing symlinks": both `make install` runs link to the same target, so the test cannot detect whether the second run updates the symlink. It checks only status 0 (line 214) and that `autopilot-dispatch` is a symlink (line 215).
- `tests/test_install.bats:287` "examples: autopilot.conf contains all known AUTOPILOT_* variables" and `tests/test_install.bats:300` "examples: autopilot.conf documents all variables from config.sh": `:287` checks 8 names. `:300` checks only the first 40 of the 61 names in `_AUTOPILOT_KNOWN_VARS` (`lib/config.sh:17-77`), through `head -40` (line 311). On `50ce991`, 12 of the other 21 names are not in `examples/autopilot.conf`: AUTOPILOT_MAX_TEST_OUTPUT, AUTOPILOT_REVIEWER_INTERACTIVE, AUTOPILOT_TIMEOUT_REVIEWER_INTERACTIVE, AUTOPILOT_MAX_DIFF_REDUCTION_RETRIES, AUTOPILOT_CODEX_MODEL, AUTOPILOT_CODEX_MIN_CONFIDENCE, AUTOPILOT_TIMEOUT_CODEX, AUTOPILOT_SELF_UPDATE_INTERVAL, AUTOPILOT_WORKTREE_CLEANUP_INTERVAL, AUTOPILOT_WORKTREE_MAX_AGE, AUTOPILOT_FIXER_RESUME_SESSION and AUTOPILOT_IDLE_PULL_INTERVAL (checked with `grep` 2026-09-24).
- `tests/test_init.bats:324` "init: full re-run is idempotent": three of the four SKIP checks match unrelated output. `bin/autopilot-init:458` prints "Edit tasks.md if needed, then run: autopilot start" after every `[SKIP]` line, so `*"SKIP"*"tasks.md"*` (line 341) holds whenever any `[SKIP]` line appears. `*"SKIP"*".autopilot/"*` (line 343) also matches `[SKIP] .autopilot/PAUSE already exists` (`bin/autopilot-init:413`). `*"SKIP"*"autopilot.conf"*` (line 342) matches any `[SKIP]` line followed later by a line that names autopilot.conf. Only the PAUSE check (line 344) is specific. The file comparisons at lines 336-338 are bare `[[ ]]` lines, covered by task 211.

**Suggested path:**

For each test above, make the test fail when the behavior described in its name is broken, or rename it to describe what it checks. Change no other test.

- `test_git_ops_pr.bats:28`: commit or ignore `.autopilot/` first so the working tree is clean. Then assert that HEAD is unchanged and that `pipeline.log` contains the `[WARNING]` "No changes to commit" line.
- `test_hooks.bats:228`: assert that the command string contains `\" >&2`, or run the command with a failing `git` and check stderr.
- `test_hooks.bats:645`: assert that the output does not contain `ok 1 test passes`, or have the mock record its calls and assert exactly one call.
- `test_hooks.bats:449`: compare `settings.json` with its original contents after removal and repeat the install and removal. Alternatively, rename the test to say it installs and removes the hooks once.
- `test_git_ops_worktree.bats:83` and `:225`: also assert that HEAD still points to the same commit and that `git status --porcelain` produces no output, or rename the tests to say the checked-out branch is unchanged.
- `test_install.bats:108`, `:117`, `:126`, `:135` and `:155`: add a `parallel` mock to the install mock template or use a PATH without the system directories. Check the dependency's own output line, for example the exact text `✗ git     MISSING`.
- `test_install.bats:208`: create the symlink with a different target first, then assert that `make install` points it at the new target.
- `test_install.bats:287` and `:300`: read the whole `_AUTOPILOT_KNOWN_VARS` list (drop `head -40`) and add the 12 missing names to `examples/autopilot.conf`, or use names that say which names are checked.
- `test_init.bats:324`: match the exact lines `[SKIP] tasks.md already exists`, `[SKIP] autopilot.conf already exists` and `[SKIP] .autopilot/ already in .gitignore` (`bin/autopilot-init:173`, `:210`, `:336`).

**Tests:** `tests/test_git_ops_pr.bats`, `tests/test_hooks.bats`, `tests/test_git_ops_worktree.bats`, `tests/test_install.bats`, `tests/test_init.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 218: Make the weak integration and live-test tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even when the behavior described in its name is broken. The findings come from reading the code at `origin/main` `50ce991` without running the tests.

- `tests/test_integration.bats:101` "integration: retry count resets correctly across task advance": the name promises that advancing a task resets the retry count. The test calls `reset_retry` and `reset_test_fix_retries` directly and never calls `_advance_task` (`lib/dispatch-helpers.sh:188`), which resets the counters through `_reset_all_counters` (called at line 203, defined at line 331). Removing `reset_retry` from `_reset_all_counters` would not fail it. Asserts: lines 109, 113, 118 and 120.
- `tests/test_integration.bats:260` "integration: state json correct at each step with counters": the name promises checks at each step. The asserts (lines 276-278) read `current_task`, `status` and `retry_count` once, after one `update_status` call.
- `tests/test_integration.bats:323` "integration: stuck merging state recoverable": the name promises recovery from a stuck merging status. The test walks the statuses with `update_status` and asserts that `update_status` accepts merging to reviewed (line 337), the same transition as "integration: merging rejection loops back to reviewed" (line 232). No recovery code runs. The dispatcher recovers a stuck merging status through `_handle_merging`, which calls `_handle_crash_recovery` (`lib/dispatch-handlers.sh:1059`) and goes to fixed, not reviewed ("merging: crash recovery with retries left goes to fixed", `tests/test_dispatcher_handlers.bats:217`).
- `tests/test_integration.bats:344` "integration: malformed config lines ignored safely": the config has four malformed lines (`INVALID_LINE_NO_PREFIX=123`, `=missing_key`, `AUTOPILOT_UNKNOWN_VAR=should_be_ignored` and the indented `AUTOPILOT_MAX_LOG_LINES = 500`). The asserts check the two valid lines (lines 360-361) and only one malformed line: the indented one keeps the default 50000 (line 364). Nothing checks that `AUTOPILOT_UNKNOWN_VAR` or `INVALID_LINE_NO_PREFIX` stays unset.
- `tests/test_integration.bats:775` "integration: test gate SHA flag prevents redundant runs": the test checks only that the flag can be written, read and cleared (lines 786 and 791). It does not check that `_resolve_test_cmd` returns `TESTGATE_ALREADY_VERIFIED` when the flag equals HEAD (`lib/testgate.sh:99`).
- `tests/test_live_test_doctor.bats:158` "status: shows warn level when live test failed": the name promises the warn level. The asserts check status 0 (line 165) and that the output contains "FAIL — 4/6 merged" (line 167), the fixture's Result value. `_check` (`bin/autopilot-status:82`) prints that detail at every level; only the icon differs, and the warn icon (line 90) is not checked. `live_test_result_level` (`lib/live-test-status.sh:150-156`) picks the level.
- `tests/test_live_test_run.bats:312` "setup_github_remote validates LIVE_TEST_GITHUB_ORG is set": the test checks that the output of `declare -f _setup_github_remote` contains `LIVE_TEST_GITHUB_ORG` (line 317, a bare mid-test `[[ ]]`) and `is not set` (line 318). The guard (`lib/live-test-run.sh:111-114`) never runs because `lib/live-test.sh:12` makes `LIVE_TEST_GITHUB_ORG` readonly. The test would pass if the condition were broken but still contained the same text.

**Suggested path:**

For each test above, make the test fail when the behavior described in its name is broken, or rename it to describe what it checks. Change no other test.

- `test_integration.bats:101`: set the status to merged, call `_advance_task` and assert that `retry_count` is 0, or rename the test to say it checks `reset_retry`.
- `test_integration.bats:260`: check the fields after each step, or rename the test to describe the single check.
- `test_integration.bats:323`: call `_handle_merging` with no merge retries and check the recovery result, or rename the test to describe the transition it checks.
- `test_integration.bats:344`: also assert that `AUTOPILOT_UNKNOWN_VAR` and `INVALID_LINE_NO_PREFIX` are unset after `load_config`.
- `test_integration.bats:775`: with the flag set to HEAD, assert that `_resolve_test_cmd` returns `TESTGATE_ALREADY_VERIFIED`, or rename the test to say it checks writing, reading and clearing the flag.
- `test_live_test_doctor.bats:158`: assert that the "Live test" line shows the warn icon.
- `test_live_test_run.bats:312`: use a name that says it checks the function source, or run the guard with `LIVE_TEST_GITHUB_ORG` empty and assert status 1 and the error text. Sourcing `lib/live-test-run.sh` also sources `lib/live-test.sh` (line 13), so the variable is readonly wherever the function comes from the library; a test that runs the guard needs a way to load it without that readonly value, and the PR states which it chose.

**Tests:** `tests/test_integration.bats`, `tests/test_live_test_doctor.bats`, `tests/test_live_test_run.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 219: Make the weak merger, discussion and metrics tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even when the behavior described in its name is broken. Unless an entry says otherwise, the findings come from reading the code at `origin/main` `50ce991` without running the tests.

- `tests/test_merger.bats:122` "parse_verdict ignores partial matches", `:155` "parse_verdict ignores VERDICT line with 'rejection' suffix", `:165` "parse_verdict ignores VERDICT line with 'REJECTED' suffix", `:174` "parse_verdict ignores VERDICT line with 'APPROVAL' suffix" and `:183` "parse_verdict ignores VERDICT line with 'disapproval' text": each name promises that the first `VERDICT:` line is not taken as a verdict. Each text ends with a clean `VERDICT:` line, and the assert (lines 127, 162, 171, 180, 189) checks that line's verdict. `parse_verdict` keeps the last matching line (`lib/merger.sh:48-51`), so the result is the same whether or not the first line matches. With the regex before Task 50 (`69477ec`), `VERDICT:[[:space:]]*(APPROVE|REJECT)` without the `$` anchor, the last line still decides, so all five give the same result (reasoned from the code, not run).
- `tests/test_merger.bats:258` "write_diagnosis_hints creates .autopilot dir if missing": the name promises that a missing `.autopilot` is created. Line 263 runs `mkdir -p "${fresh_dir}/.autopilot/logs"` before the call, so `.autopilot` exists. The assert checks that the hints file exists (line 267).
- `tests/test_merger.bats:308` "extract_rejection_feedback ignores VERDICT: REJECTED line": the name promises that the REJECTED line does not start the extraction. With the regex before Task 50 (`VERDICT:[[:space:]]*REJECT`, no `$`), the REJECTED line and the REJECT line are both skipped by `continue` (`lib/merger.sh:87-89`), and only "Fix the error handling." is collected, so the asserts (lines 316-317) pass with either regex.
- `tests/test_merger.bats:556` "_poll_mergeability returns immediately when status is CLEAN", `:564` "_poll_mergeability polls UNKNOWN until resolved" and `:594` "_poll_mergeability proceeds after timeout with UNKNOWN": each asserts only exit status 0 (lines 561, 591, 606). `_poll_mergeability` returns 0 on every path (`lib/merger.sh:278-309`). `:556` does not check that it did not poll, `:564` never reads its call counter file, and `:594` does not check that it waited for the timeout.
- `tests/test_merger.bats:611` "squash_merge_pr reopens closed PR then merges": the name promises a reopen. The `gh` mock reports state OPEN (lines 617-618), so no reopen runs. The asserts check exit 0 (line 629) and a `pr merge 42` call (line 631).
- `tests/test_merger.bats:1128` "_ensure_pr_open_for_merge detects state correctly when gh emits stderr on success": the name promises that the state is read correctly. The only assert is exit 0 (line 1148). `_ensure_pr_open_for_merge` (`lib/merger.sh:217`) returns 0 for OPEN, for a state it cannot read (WARNING "Could not determine state of PR #42 — proceeding"), and, with this mock's `*) return 0`, after reopening a misread CLOSED.
- `tests/test_merger_comments.bats:112` "truncate_discussion truncates to max lines keeping most recent": the name promises that 5 lines are kept. The asserts check that "line 20" and "line 17" are present and "line 1" is absent (lines 122-124). Keeping 10 lines would also pass.
- `tests/test_merger_comments.bats:160` "truncate_discussion uses default max of 2000 lines": the test supplies 10 lines and checks that none are removed (lines 171-173). Any default above 10 passes. The default is `_DISCUSSION_MAX_LINES=2000` (`lib/discussion.sh:20`).
- `tests/test_merger_comments.bats:309` "run_merger works when no discussion comments exist": `run_merger ... || true` (line 351) discards the exit status. The only assertion is `! grep -qF "PR Discussion" "$prompt_log"` (line 354). It also passes if `prompt.log` was never written because grep then exits with status 2.
- `tests/test_metrics.bats:324` "record_task_complete validates numeric fields": the `gh` mock returns "bad", null and "" for additions, deletions and changedFiles. The assert (line 345) checks only the row prefix `1,merged,10,`, which comes from the arguments. `lines_added`, `lines_removed` and `files_changed` (`lib/metrics.sh:258-261`, `_validate_int`) are not checked.
- `tests/test_metrics.bats:807` "record_claude_usage validates cost as decimal": the test checks that the valid input cost 1.234 appears in the row (line 820). It never tests an invalid cost (`_validate_decimal`, `lib/metrics.sh:90-92`).
- `tests/test_metrics.bats:193` "parse_iso_epoch converts ISO timestamp to epoch": the asserts check that the result is digits (line 196, a bare mid-test `[[ ]]`) and greater than 1700000000 (line 197); the exact value is not checked, so the current time would pass. From the code, the name may be false: `/bin/date` rejects `-d`, so `_parse_iso_epoch` (`lib/metrics.sh:114-121`) runs `date -j -f '%Y-%m-%dT%H:%M:%SZ'`, which reads the literal `Z` timestamp as local time. Verified 2026-09-24 on the Studio at UTC+0800: `date -j -f '%Y-%m-%dT%H:%M:%SZ' "2024-01-15T10:30:00Z" +%s` prints 1705285800, and with `-u` it prints 1705314600, the UTC value. The four callers (`lib/metrics.sh:128-129`, `:145-146`) take differences of two parsed values.
- `tests/test_metrics.bats:182` "timer_log includes elapsed seconds": the grep pattern `TIMER: slow step ([0-9]*s)` (line 188) also matches `(s)` with no digits. The test does not check that the value is 5. `timer_log` is at `lib/metrics.sh:103-109`.

**Suggested path:**

For each test above, make the test fail when the behavior described in its name is broken, or rename it to describe what it checks. Change no other test.

- `test_merger.bats:122`, `:155`, `:165`, `:174` and `:183`: put the suffixed line last or use it alone and assert a non-zero status. "parse_verdict rejects VERDICT line with trailing letters" (line 224) and "parse_verdict rejects VERDICT line with APPROVED suffix" (line 231) do this. Alternatively, use the other verdict on the valid line.
- `test_merger.bats:258`: do not create `.autopilot` before the call (`log_msg` creates `.autopilot/logs` itself, `lib/state.sh:204`).
- `test_merger.bats:308`: put a line between the REJECTED line and the REJECT line and assert that it is not in the result.
- `test_merger.bats:556`, `:564` and `:594`: assert that the counter file reads 3 (`:564`), and assert the "resolved to" or "still UNKNOWN after" log lines or the number of `check_pr_mergeable` calls.
- `test_merger.bats:611`: report CLOSED, stub `sleep`, and assert that `pr reopen 42` is logged before `pr merge 42`.
- `test_merger.bats:1128`: also assert that `pipeline.log` has no "Could not determine state" line and that no `pr reopen` call was made.
- `test_merger_comments.bats:112`: assert the kept line count, or that "line 15" is absent.
- `test_merger_comments.bats:160`: call with 2001 lines and no max and assert truncation, and with 2000 lines and assert none.
- `test_merger_comments.bats:309`: assert `run_merger`'s status and that `prompt.log` exists.
- `test_metrics.bats:324`: assert that `lines_added`, `lines_removed` and `files_changed` are 0 in the row.
- `test_metrics.bats:807`: add an invalid cost and assert 0 in the `cost_usd` column.
- `test_metrics.bats:193`: first add an assert of the exact epoch 1705314600. From the `date` output above, it would fail on the Studio. Then the PR either makes `_parse_iso_epoch` parse the `Z` timestamp as UTC or narrows the name, and states which it changed.
- `test_metrics.bats:182`: match `([0-9][0-9]*s)`, or check that the value is 5 or 6.

**Tests:** `tests/test_merger.bats`, `tests/test_merger_comments.bats`, `tests/test_metrics.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 220: Make the weak network, perf-summary, postfix, PR-comment and pre-merge tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even when the behavior described in its name is broken. Unless an entry says otherwise, the findings come from reading the code at `origin/main` `50ce991` without running the tests.

- `tests/test_network_errors.bats:295` "network counter: _exhaust_retries resets network retries": the name promises that `_exhaust_retries` resets the network retry count. The assert (:311) checks that `get_network_retries` is 0 after `_retry_or_diagnose`. With the non-network error "Coder crash", `_retry_or_diagnose` calls `reset_network_retries` itself (`lib/dispatch-helpers.sh:382`) before it calls `_exhaust_retries` (:390), so the assert holds even if `_reset_all_counters` (:337) stopped resetting the count. Nothing checks that the exhaust path ran.
- `tests/test_perf_summary.bats:408` "post_performance_summary_bg returns immediately": the name promises that the call does not wait for the post. The asserts check that `elapsed` in whole seconds is below 2 (:438) and that pipeline.log has "PERF_SUMMARY: spawned background post" (:441). The mock `gh` sleeps 0.5 s and `post_performance_summary` makes one `gh` call (`lib/perf-summary.sh:298`), so a blocking call also finishes in 0 or 1 whole seconds. `post_performance_summary_bg` writes the log line itself after the `&` (`lib/perf-summary.sh:311-317`).
- `tests/test_perf_summary.bats:521` "build_performance_summary phase-only row stays column-aligned": the name promises that the Test gate row has the header's columns. The assert (:533) checks only that field 8 is "—". A row with one dash too few or too many still has "—" in field 8.
- `tests/test_perf_summary.bats:538` "build_performance_summary shows retry counts": the name promises the retry counts of the rows. The assert (:553) checks that the Coder row contains `| 2 |`. The test sets `test_fix_retries` to 1 but creates no fixer JSON, so `build_performance_summary` prints no Fixer row (`lib/perf-summary.sh:185-193`) and that count is never shown or checked.
- `tests/test_postfix.bats:202` "run_fix_tests reads fix-tests.md prompt": the name promises that `run_fix_tests` reads prompts/fix-tests.md. The asserts check that the file exists (:204) and that `_read_prompt_file` output contains "Test Fixer Agent" (:208). The test never calls `run_fix_tests`.
- `tests/test_postfix.bats:511` "_run_postfix_tests clears stale output log before running": the test checks only after the call that the log is absent or does not contain "stale" (:525-529). `_run_postfix_tests` calls `write_test_gate_output` to overwrite the log with the current run's output (`lib/postfix.sh:360`, `lib/testgate.sh:43-48`). The check would pass even if `clear_test_gate_artifacts` (`lib/postfix.sh:310`) were removed. The test does not check the stale `test_gate_duration` written at :514.
- `tests/test_pr_comments.bats:168` "test failure comment truncates output to AUTOPILOT_TEST_OUTPUT_TAIL": the name promises that the comment keeps only the last `AUTOPILOT_TEST_OUTPUT_TAIL` (5) lines. The asserts check that lines 100 and 96 are present (:179-180) and line 1 is absent (:182). If the variable were ignored and the default 80 lines (21-100) were used, all three checks still hold.
- `tests/test_pr_comments.bats:221` "post_fixer_result_comment posts with test pass status": the name promises that the posted comment shows the pass status. The asserts check status 0 (:228) and that the gh call log exists (:229). The comment body is not captured or checked.
- `tests/test_pre_merge_tests.bats:62` "pre-merge tests: mismatched SHA runs tests and proceeds on pass", `tests/test_pre_merge_tests.bats:87` "pre-merge tests: no SHA flag with no test cmd returns SKIP (proceed)" and `tests/test_pre_merge_tests.bats:194` "fixed: SHA mismatch runs tests, pass proceeds to merger": the names promise that the test gate runs (:62, :194) or returns SKIP (:87). The asserts check only that `_run_pre_merge_tests` returns 0 (the call at :66 and :90; the `[ "$exit_code" -eq 0 ]` lines at :68 and :92 read `$?` after a call that already passed) or that the status is merged (:205). `_run_pre_merge_tests` returns 0 for PASS, SKIP and ALREADY_VERIFIED alike (`lib/dispatch-handlers.sh:1022`), and with `AUTOPILOT_TEST_CMD="true"` a skipped run and a passing run give the same result. The test at :47 checks the "running pre-merge test gate" log line for the same setup as :62.

**Suggested path:**

For each test above, make the test fail when the behavior described in its name is broken, or rename it to describe what it checks. Change no other test.

- `test_network_errors.bats:295`: call `_exhaust_retries` directly with `network_retry_count` 10 and assert 0, or a name that says it goes through `_retry_or_diagnose`.
- `test_perf_summary.bats:408`: make the mock `gh` delay longer than the elapsed threshold, so a blocking call fails the check.
- `test_perf_summary.bats:521`: assert that the Test gate row has as many fields as the header row.
- `test_perf_summary.bats:538`: add fixer JSON and assert that the Fixer row's Retries cell is 1, or rename the test to say it checks only the Coder retry count.
- `test_postfix.bats:202`: call `run_fix_tests` with a stub `run_claude` that records its arguments and assert that the system prompt holds the fix-tests.md text, or a name that says it checks the prompt file.
- `test_postfix.bats:511`: have the mocked `_run_test_cmd` record whether the stale log exists when the mock runs. Assert that the log was absent at that point.
- `test_pr_comments.bats:168`: assert that "test output line 95" is absent.
- `test_pr_comments.bats:221`: capture the comment body and check the pass status text, as the test at :232 does with "Passed", or rename the test to say it checks that gh is called.
- `test_pre_merge_tests.bats:62` and `:194`: assert the "Running test gate: true" line that `run_test_gate` logs before it runs the command (`lib/testgate.sh:218`). `:87`: assert the "No test command detected — skipping" line that `run_test_gate` logs on SKIP (`lib/testgate.sh:116`, called at :213).

**Tests:** `tests/test_network_errors.bats`, `tests/test_perf_summary.bats`, `tests/test_postfix.bats`, `tests/test_pr_comments.bats`, `tests/test_pre_merge_tests.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 221: Make the weak preflight, ramdisk and rebase tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass when the behavior its name states is broken. Read from the code on `origin/main` `50ce991`, not run, unless an entry says otherwise. Four of the `tests/test_ramdisk.bats` tests define their own copy of the function they name inside `bash -c`, so the library function in `lib/ramdisk.sh` does not run.

- `tests/test_preflight.bats:152` "check_dependencies reports all missing deps not just first": the test checks status 1 (:166) and that the log names nonexistent_claude, jq and gh (:171-173). Only git and timeout are on PATH (:159-163), so parallel is also missing (`_PREFLIGHT_DEPS`, `lib/preflight.sh:23`). The test does not check that the log names parallel.
- `tests/test_preflight.bats:273` "is_interactive returns based on stdin TTY status": the name promises a result that follows the TTY status. The assert (:276) checks only that it returns 1 under bats. An `is_interactive` that always returned 1 passes.
- `tests/test_preflight_launchd.bats:236` "check_launchd_path warns with dep location when on shell PATH but not launchd PATH": the test checks status 0 (:245) and that the log contains "found at" (:250) and "is not in the launchd plist PATH" (:251). It does not check the dependency location that `lib/preflight.sh:255` prints after "found at".
- `tests/test_ramdisk.bats:26` "default timeout is 10 seconds": the assert (:27) is `[ "$_DISKUTIL_TIMEOUT" = "10" ] || [ "$_DISKUTIL_TIMEOUT" = "${AUTOPILOT_RAMDISK_TIMEOUT}" ]`. `AUTOPILOT_RAMDISK_TIMEOUT` appears only in `lib/ramdisk.sh:14` and this line, so in the suite the second test compares with "" and passes when `_DISKUTIL_TIMEOUT` is empty, for example if the `:-10` default were removed.
- `tests/test_ramdisk.bats:64` "create_ramdisk: outputs dev_node and PID-based mount path": the `bash -c` script defines its own `create_ramdisk` (:82) with a mount path under /tmp. It never calls `create_ramdisk` in `lib/ramdisk.sh:73`. The assertions match only the prefixes "AutopilotTests-" at :106 and "/dev/disk99 /tmp/_ramdisk_fake_mount_" at :108. Neither checks the PID.
- `tests/test_ramdisk.bats:182` "detach_ramdisk: no-op when device node is empty": the mock `hdiutil` prints SHOULD_NOT_BE_CALLED to stdout, but `detach_ramdisk` redirects `hdiutil` output to /dev/null (`lib/ramdisk.sh:39`). The check at :190 passes whether or not `hdiutil` runs.
- `tests/test_ramdisk.bats:195` "_list_autopilot_volumes: returns only matching volume names": the script does not source `lib/ramdisk.sh` and defines its own `_list_autopilot_volumes` (:203); `lib/ramdisk.sh:62` does not run.
- `tests/test_ramdisk.bats:220` "two subshells get different PID-based volume names": the test builds both names itself with `bash -c 'echo "AutopilotTests-$$"'` (:222-223) and calls no library function. It checks only that `$$` differs between two shells. It never checks the name `create_ramdisk` builds (`lib/ramdisk.sh:83`).
- `tests/test_ramdisk.bats:229` "cleanup_stale_ramdisks: uses non-force detach for in-use safety": the script defines its own `cleanup_stale_ramdisks` (:237), so the function at `lib/ramdisk.sh:44` never runs. The check at :253-255 runs only if the trace file exists. The test therefore passes when `hdiutil` is never called.
- `tests/test_rebase_cycle.bats:408` "no rebase needed: CLEAN status skips rebase, merger runs": the test does not check whether the merger runs. The `run_merger` mock (:425) records nothing. The assertions check only that no rebase ran (:432) and that the status is merged (:435). `merger_exit` starts at 0 (`lib/dispatch-handlers.sh:980`), which is `MERGER_APPROVE` (`lib/merger.sh:32`). With that value, `_handle_merger_result` would set the status to merged even without a `run_merger` call.

**Suggested path:**

Each test above must fail if the behavior named in the test breaks. Otherwise, rename the test to state what it checks. Change no other test.

- `test_preflight.bats:152`: also assert "Missing dependency: parallel", or a name that says which dependencies are checked.
- `test_preflight.bats:273`: rename the test to say it returns 1 when stdin is not a TTY, or add a second case where stdin is a TTY.
- `test_preflight_launchd.bats:236`: assert that the log line contains the directory of a dependency on the test shell's PATH, for example `$(dirname "$(command -v git)")`.
- `test_ramdisk.bats:26`: assert `[ "$_DISKUTIL_TIMEOUT" = "10" ]` with `AUTOPILOT_RAMDISK_TIMEOUT` unset.
- `test_ramdisk.bats:64`, `:195` and `:229`: run the library function with mocks for `hdiutil`, `diskutil` and the volume listing, or rename the tests to say they test a copy. For `:229`, also assert that the trace file exists.
- `test_ramdisk.bats:182`: make the mock `hdiutil` write a trace file and assert that the file is absent.
- `test_ramdisk.bats:220`: get the two names by calling `create_ramdisk` in two subshells with mocked `hdiutil` and `diskutil`, or rename the test to say it checks `$$`.
- `test_rebase_cycle.bats:408`: make the `run_merger` mock record its call and assert that the call occurred.

**Tests:** `tests/test_preflight.bats`, `tests/test_preflight_launchd.bats`, `tests/test_ramdisk.bats`, `tests/test_rebase_cycle.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 222: Make the weak reviewer, review-cron and session-cache tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even if the behavior named in the test breaks. Unless an entry says otherwise, the findings come from reading the code on `origin/main` at `50ce991` without running the tests.

- `tests/test_review_args.bats:84` "_is_reviewer_paused returns false at max retries (boundary)": the name describes a boundary at `AUTOPILOT_MAX_REVIEWER_RETRIES`. `_is_reviewer_paused` (`lib/review-runner.sh:277-286`) and `is_in_reviewer_cooldown` (`lib/state.sh:390`) read only the cooldown. Neither reads `reviewer_retry_count` or `AUTOPILOT_MAX_REVIEWER_RETRIES`. The test passes for any retry count and checks the same condition as :79. Without a cooldown, the reviewer is not paused.
- `tests/test_review_cron.bats:14` "quick guard: PAUSE file causes immediate exit", `:22` "quick guard: exits when review lock held by live PID", `:31` "quick guard: proceeds when review lock held by dead PID" and `:40` "quick guard: no lock file allows entry": each runs `bin/autopilot-review` with the state pending and asserts exit 0 (:17, :26, :37, :44); :14 and :22 also assert that the status is still pending (:19, :28). The script exits 0 at the quick guard (`bin/autopilot-review:72`), after a bootstrap failure (:75), and after any cron review result (:88), and `_run_cron_review` returns `REVIEW_SKIP` without a change when the state is not pr_open (`lib/review-runner.sh:44-48`). So the tests pass whether the guard stops the script or not. In :14, `touch` creates an empty PAUSE file, which `check_quick_guards` treats as a soft pause and lets through (`lib/entry-common.sh:122-131`), so that test never exercises an immediate exit. These tests reach `check_self_update` (`bin/autopilot-review:80`); see task 193.
- `tests/test_review_cron.bats:200` "review cycle: uses placeholder when head SHA unavailable": the assertion (:220) checks only that `_execute_review_cycle` returns `REVIEW_OK`. The test checks neither the "unknown" placeholder nor its WARNING "could not determine head SHA ... using placeholder" (`lib/review-runner.sh:141-144`).
- `tests/test_review_runner.bats:127` "phase 1 exhausted logs CRITICAL and enters phase 2": the name promises the CRITICAL line and phase 2. The assert (:144) checks only the CRITICAL "Phase 1 retries exhausted" text. Entering phase 2, a 300 s cooldown for retry count 5 (`_compute_reviewer_cooldown`, `lib/review-runner.sh:289-306`), is not checked.
- `tests/test_reviewer.bats:81` "get_repo_slug extracts owner/repo from HTTPS URL", `:89` "get_repo_slug extracts owner/repo from SSH URL", `:99` "get_repo_slug handles URL without .git suffix", `:109` "get_repo_slug fails for non-github URL" and `:118` "get_repo_slug fails for directory without git": each calls `_use_real_get_repo_slug` (:59), which defines a copy of `get_repo_slug` in the test file, without the cache, instead of running the library function (`lib/git-ops.sh:41`). A change to the library does not fail them. `tests/test_git_ops_edge.bats:13`, `:22`, `:31` and `:47` have the same names as :81, :89, :99 and :109 and run the library function (`tests/helpers/git_ops_setup.bash` sources `lib/git-ops.sh` and uses the git template with no `get_repo_slug` mock).
- `tests/test_reviewer.bats:253` "_read_persona_file strips YAML frontmatter": the test checks that "interactive: true" is absent (:267-270) and the body line is present (:272). The test would pass if the output still contained both `---` lines.
- `tests/test_reviewer_exec.bats:139` "fetch_pr_diff sampled diff contains first ~200KB of diff content": the name promises the first 200 KB of the diff. The asserts check exit code 3 (:155) and that the file contains "Sampled diff" (:158) and "diff-line-content" (:159). The 200,000-byte cut (`head -c 200000`, `lib/reviewer.sh:95`) is not checked, and the mock diff is 360,000 bytes, so the test passes if the whole diff is copied.
- `tests/test_reviewer_exec.bats:538` "_wait_for_reviewers writes timeout meta for killed process": the name promises that the timed-out process is killed. The asserts check that the meta file exists (:549) with exit code 124 (:557). Nothing checks that the `sleep 60` process is gone, and the test's last line, `kill "$pid" 2>/dev/null || true` (:559), would hide a missing kill. No test in tests/ calls `_kill_reviewer_group` (`lib/reviewer.sh:453`).
- `tests/test_reviewer_posting_format.bats:232` "_write_reviewed_json creates file atomically": the assertions check that reviewed.json exists and contains "sha1". The test does not check whether the write uses the temporary file and `mv -f` that make it atomic (`lib/reviewer-posting.sh:115-117`).
- `tests/test_session_cache.bats:190` "_write_cached_hash stores hash atomically" and `:206` "_write_warm_marker stores marker atomically": each test checks only the file content. Neither checks whether the write uses a temporary file and `mv -f` (`lib/session-cache.sh:185-188`).
- `tests/test_session_cache.bats:429` "prewarm_session skips when cache is valid": the assertion checks only status 0. The template's mock `claude` succeeds (`tests/helpers/test_template.bash`, `_create_template_mocks`), so `prewarm_session` also returns 0 when it warms the cache instead of skipping. No mock records calls to `claude`, and the test does not check for the DEBUG line "Session cache valid, skipping prewarm" (`lib/session-cache.sh:275`).

**Suggested path:**

Each test above must fail if the behavior named in the test breaks. Otherwise, rename the test to state what it checks. Change no other test.

- `test_review_args.bats:84`: rename the test to say the reviewer is not paused at retry count 3 when there is no cooldown, or test the retry limit if one is intended.
- `test_review_cron.bats:14`, `:22`, `:31`, `:40`: make each test distinguish whether the guard stops the script or lets it continue. For example, set the state to pr_open and check whether the `gh` mock was called. For `:14`, write non-empty text to PAUSE so `check_quick_guards` treats it as a hard pause (`lib/entry-common.sh:125-127`).
- `test_review_cron.bats:200`: check for the "using placeholder" log line or assert the value of the SHA passed to `post_review_comments`.
- `test_review_runner.bats:127`: check the cooldown after the sixth failure, for example by checking for the WARNING "cooldown 300s" (`lib/review-runner.sh:329-330`), or remove "enters phase 2" from the test name.
- `test_reviewer.bats:81`, `:89`, `:99`, `:109`, `:118`: run the library function or rename the tests to say they test a copy.
- `test_reviewer.bats:253`: assert that the output equals the body line.
- `test_reviewer_exec.bats:139`: assert that the sampled section contains 200,000 bytes of the diff or that the file is shorter than the 360,000-byte diff.
- `test_reviewer_exec.bats:538`: after `_wait_for_reviewers`, assert that `wait "$pid"` returns 143. A check on 2026-09-24 with `/bin/bash` 3.2.57 confirmed that after `kill` terminates a background `sleep 60`, `wait` on its PID returns 143.
- `test_reviewer_posting_format.bats:232`, `test_session_cache.bats:190` and `:206`: define a `mv` function that records its arguments and assert that `mv -f` moved a temporary file to the target. Alternatively, remove "atomically" from the test names.
- `test_session_cache.bats:429`: make the `claude` mock record its calls and assert that no call occurred.

**Tests:** `tests/test_review_args.bats`, `tests/test_review_cron.bats`, `tests/test_review_runner.bats`, `tests/test_reviewer.bats`, `tests/test_reviewer_exec.bats`, `tests/test_reviewer_posting_format.bats`, `tests/test_session_cache.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 223: Make the weak soft-pause, spec-review, state and status tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even if the behavior named in the test breaks. Unless an entry says otherwise, the findings come from reading the code on `origin/main` at `50ce991` without running the tests.

- `tests/test_soft_pause.bats:118` "soft pause: two ticks with empty PAUSE file both block at phase boundary": the test does not establish that both ticks stop. For tick 1, it checks status 0 (:123) and a "Soft pause" line in pipeline.log (:124). For tick 2, it checks only status 0 (:128). Under `run`, `check_soft_pause` (lib/entry-common.sh:149) also gives status 0 when it returns without calling `exit`. The log already contains the "Soft pause" line from tick 1, so that line cannot establish that tick 2 stopped.
- `tests/test_soft_pause.bats:241` "soft pause after merge: last task completes without soft pause exit": the name promises that the last task does not stop at the soft pause. The asserts check status 0 (:247) and state status "completed" (:250). Under `run`, an `exit 0` from `check_soft_pause` also gives status 0, and no assert reads pipeline.log. From the code, the name may be false: `_finalize_merged_task` (lib/dispatch-helpers.sh:82) ends with `if [[ "$new_status" == "pending" ]]; then ...; fi` (:159-161), which returns 0 when the status is completed, so `_handle_merged` calls `check_soft_pause` (lib/dispatch-helpers.sh:74-76), which logs "Soft pause" and calls `exit 0` when PAUSE is empty (lib/entry-common.sh:155-158).
- `tests/test_spec_review.bats:314` "_fetch_combined_diff concatenates diffs for each PR": the name implies a section for each of PRs 10, 11 and 12. The assertions check "PR #10", "PR #12" and "diff for PR 10" (:328-330). The test checks neither the "PR #11" header nor the diff text for PRs 11 and 12. It would pass if the loop skipped PR 11.
- `tests/test_spec_review.bats:995` "run_spec_review_async logs PID": the name promises that the log names the PID. The assert checks only "Spec review spawned in background" (:1008). The PID is the "(PID=...)" part of the same message (lib/spec-review-async.sh:92), so a message without it would pass.
- `tests/test_spec_review_async.bats:260` "async lifecycle: spawn, check running, complete, check done": the name promises a "check running" step. The asserts check the PID file after the spawn (:266), status 0 from `check_spec_review_completion` after the wait (:277), and that the PID and exit files are removed (:280-281). `check_spec_review_completion` is never called while the review runs, so its status 1 for a live PID (lib/spec-review-async.sh:138-141) is not checked. `pid` (:268-269) is assigned and never used.
- `tests/test_spec_review_async.bats:340` "check_spec_review_completion logs stderr as DEBUG on success": the name promises the stderr text at level DEBUG. The assert (:350) is `[[ "$log_content" == *"DEBUG"* ]] || [[ "$log_content" == *"debug info only"* ]]`, which passes when the stderr text is logged at any level (the level is set at lib/spec-review-async.sh:159).
- `tests/test_spec_review_async.bats:382` "_cleanup_old_stderr_logs keeps 5 most recent files": the name promises that the 5 newest files remain. The asserts check that tasks 1 and 2 are removed and tasks 3 and 7 remain (:397-400). Tasks 4, 5 and 6 are not checked.
- `tests/test_state.bats:198` "log_msg rotates when exceeding AUTOPILOT_MAX_LOG_LINES": the name promises that `log_msg` rotates the log. After 25 `log_msg` calls the test calls `flush_log_rotation` (tests/helpers/test_template.bash:206-208), which calls `_rotate_log` (lib/state.sh:228) directly, and asserts 10 lines (:213). `log_msg` itself rotates only when `_LOG_MSG_COUNT` reaches `_LOG_ROTATE_INTERVAL` = 1000 (lib/state.sh:193, :217-221), so the test checks `_rotate_log`, not `log_msg`. Related: task 191 (rotation never runs across ticks).
- `tests/test_state.bats:216` "log_msg rotation preserves most recent lines": the name promises that rotation keeps the newest lines. The assert checks that the last line contains "line 15" (:230), which also holds when no rotation runs.
- `tests/test_state.bats:657` "log_msg throttles rotation to every _LOG_ROTATE_INTERVAL messages": the name promises rotation every `_LOG_ROTATE_INTERVAL` messages. The assert checks that 10 messages leave 10 lines (:670), so only the absence of rotation below the interval is checked; the rotation at the interval is not.
- `tests/test_state.bats:673` "log_msg caches timestamp within same second": the name promises that the timestamp is reused. The asserts check that both lines start with an ISO-8601 UTC timestamp (:687, :688), which also holds when `date` runs for every message. The cache is `_LOG_CACHED_TS`, refreshed when `$SECONDS` changes (lib/state.sh:207).
- `tests/test_status.bats:76` "status: remaining tasks clamps to zero when past total": the name promises the value 0. The "Remaining tasks" line is checked with `*"0"*` (:86) and for no "-" (:87). Line 86 is a bare mid-test `[[ ]]` (task 211); after task 211 converts it, `*"0"*` still matches any value that contains a 0, such as 10. The clamp is at bin/autopilot-status:170-172.

**Suggested path:**

Each test above must fail if the behavior named in the test breaks. Otherwise, rename the test to state what it checks. Change no other test.

- `test_soft_pause.bats:118`: after tick 2, assert that pipeline.log has two "Soft pause" lines.
- `test_soft_pause.bats:241`: first add an assertion that checks whether pipeline.log contains a "Soft pause" line after the call. Run the test. Then rename the test to describe the observed behavior or change the code to match the test name. State in the PR which change you made.
- `test_spec_review.bats:314`: assert all three headers ("PR #10", "PR #11", "PR #12") and all three "diff for PR N" lines.
- `test_spec_review.bats:995`: read the PID from the first field of spec-review.pid and assert that pipeline.log contains "(PID=<that pid>)".
- `test_spec_review_async.bats:260`: call `check_spec_review_completion` before the wait and assert status 1, or remove "check running" from the test name. The mock `run_spec_review` sleeps 0.1 s and may need to sleep longer for the status check.
- `test_spec_review_async.bats:340`: assert that one log line contains "[DEBUG] Spec review background stderr (success): debug info only".
- `test_spec_review_async.bats:382`: assert that the files for tasks 3, 4, 5, 6 and 7 all remain.
- `test_state.bats:198`: drive `log_msg` to the interval (for example set `_LOG_MSG_COUNT` to 999 before the last call) and assert the rotation without `flush_log_rotation`, or use a name that says it tests `_rotate_log`.
- `test_state.bats:216`: also assert that 5 lines remain (AUTOPILOT_MAX_LOG_LINES 10 / 2) and that the first of them contains "line 11".
- `test_state.bats:657`: also assert that the log rotates when a message increases `_LOG_MSG_COUNT` to `_LOG_ROTATE_INTERVAL`.
- `test_state.bats:673`: set `_LOG_CACHED_TS` to a fixed value and `_LOG_LAST_SEC` to `$SECONDS` just before a `log_msg` call, and assert that the logged line starts with that value; or use a name that says both lines carry an ISO-8601 UTC timestamp. To keep `$SECONDS` from changing between the two statements, run `unset SECONDS; SECONDS=7` first: on /bin/bash 3.2.57, outside bats, `$SECONDS` then stayed 7 across a 1.2 s sleep (checked 2026-09-24).
- `test_status.bats:76`: assert that the last field of the "Remaining tasks" line is 0 (for example `[ "${remaining_line##* }" = "0" ]`).

**Tests:** `tests/test_soft_pause.bats`, `tests/test_spec_review.bats`, `tests/test_spec_review_async.bats`, `tests/test_state.bats`, `tests/test_status.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 224: Make the weak task-hash and test-gate tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even if the behavior named in the test breaks. Unless an entry says otherwise, the findings come from reading the code on `origin/main` at `50ce991` without running the tests.

- `tests/test_task_hash.bats:111` "task hash: mismatch detected when task modified after branch": the name promises that the warning comes from the edit to task 1 (:123). The assert checks that pipeline.log contains "task may have been renumbered" (:127-128). The test stores `extract_task "$tasks_file" 1 | _compute_hash` (:119), the hash of the raw output, which ends with two newlines because the fixture has a blank line after each task (tests/helpers/dispatcher_setup.bash:48-55). `_check_task_content_hash` hashes `_compute_hash <<< "$current_body"` (lib/dispatch-handlers.sh:56), which ends with one. Verified 2026-09-24 by sourcing lib/config.sh, lib/tasks.sh and lib/hash.sh in /bin/bash 3.2.57 on the unedited fixture: the two hashes differ. So the warning is logged whether or not the `sed` at :123 runs. The "unchanged" test (:30) stores the hash with `echo "$task_body" | _compute_hash` (:40), which matches the code.
- `tests/test_testgate.bats:481` "_run_test_cmd uses positional args for safe path handling": the test does not use a working directory whose path would break if interpolated. The assertion checks that the output of `pwd` contains `$TEST_PROJECT_DIR` (:485). `$TEST_PROJECT_DIR` is `$BATS_TEST_TMPDIR/project` (tests/helpers/test_template.bash:167). The path contains no space or quote, so `bash -c "cd $dir && ..."` would also pass. The code uses positional arguments at lib/testgate.sh:193.
- `tests/test_testgate.bats:687` "run_test_gate_background clears stale result file": the name promises that the stale result file is removed before the background run. The assert checks that the result file contains "1" after the run (:700). The background subshell writes the result with `echo "$bg_exit" > "$result_file"` (lib/testgate.sh:395), which replaces the stale "0", so "1" is there whether or not `rm -f "$result_file"` (lib/testgate.sh:377) runs. Checked 2026-09-24 with a /bin/bash 3.2.57 snippet of the same shape: `result_file="$(run_test_gate_background ...)"` (:695) returns only after the background subshell exits, because the subshell keeps the substitution's stdout open; so the `wait` at :696 has no child to wait for.
- `tests/test_testgate.bats:947` "run_test_gate clears stale output log before running": the test checks test_gate_output.log only after the run. The assertions check that the log contains "fresh output" (:958) and excludes "stale" (:959). `_handle_test_gate_result` rewrites the log with `echo "$output" > "$output_log"` (lib/testgate.sh:323). Both assertions therefore pass whether or not `clear_test_gate_artifacts` (lib/testgate.sh:208, removal at :38-39) runs. The test never checks the stale test_gate_duration written at :951.
- `tests/test_testgate.bats:301` "custom AUTOPILOT_TEST_CMD bypasses allowlist": the assertion checks that `detect_test_cmd` echoes the custom command (:305). `detect_test_cmd` (lib/detect.sh:18-26) never reads the allowlist. `_resolve_test_cmd` checks it (lib/testgate.sh:103). The test repeats "detect_test_cmd returns AUTOPILOT_TEST_CMD when set" (:110). `tests/test_integration.bats:809` "integration: custom test command bypasses allowlist in resolve" tests the bypass itself.
- `tests/test_testgate.bats:984` "_handle_test_gate_result logs not-ok lines before tail output": the assertions check that the log contains "Failing tests:" (:997), "not ok 2 test_broken" (:998) and "assertion failed" (:999) in any order. The tail output logged after `_log_failing_tests` (lib/testgate.sh:339, tail at :344-345) also contains the last two strings. Lines :997 and :998 are bare mid-test `[[ ]]` lines (task 211).

**Suggested path:**

Each test above must fail if the behavior named in the test breaks. Otherwise, rename the test to state what it checks. Change no other test.

- `test_task_hash.bats:111`: store the hash the way the code computes it (`_compute_hash <<< "$(extract_task "$tasks_file" 1)"`, as the test at :30 does with `echo`), so the test fails when the `sed` at :123 is removed.
- `test_testgate.bats:481`: run `_run_test_cmd` in a directory whose name contains a space and a quote. Assert that the output of `pwd` equals the directory path. Alternatively, rename the test to state what it checks.
- `test_testgate.bats:687`: use a test command that records whether the stale result file exists when the command runs, for example `[ -f "<result file>" ] && touch "<marker>"`. Assert that the marker is absent. The test cannot check the file while the command runs because the `$(...)` at :695 returns only after the background subshell exits. Alternatively, rename the test to state what it checks.
- `test_testgate.bats:947`: use a setup where `run_test_gate` returns before `_handle_test_gate_result` (no test command detected, so `_resolve_test_cmd` fails and `run_test_gate` returns at lib/testgate.sh:212-214), and assert that the stale test_gate_output.log and test_gate_duration are both gone; or use a name that states what is checked.
- `test_testgate.bats:301`: call `_resolve_test_cmd` with a custom command that `_is_allowed_cmd` rejects and assert status 0 and the command echoed; or use a name that says it checks `detect_test_cmd`'s output.
- `test_testgate.bats:984`: assert that the line number of "Failing tests:" in pipeline.log is smaller than the line number of "Test output (last". Alternatively, rename the test to state what it checks.

**Tests:** `tests/test_task_hash.bats`, `tests/test_testgate.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 225: Make the weak worktree tests check what their names say

**Class:** weak test
**Source:** prose-rollout report `~/projects/devops/prose-rollout/autopilot.md`, "Test docstring audit", 2026-09-24.

**Objective:**

Each test below can pass even if the behavior named in the test breaks. Unless an entry says otherwise, the findings come from reading the code on `origin/main` at `50ce991` without running the tests.

- `tests/test_worktree_agents.bats:141` "coder: defaults work_dir to project_dir when not specified": the name promises that `run_coder` without a work_dir runs in the project directory (`work_dir="${7:-$project_dir}"`, lib/coder.sh:169). The only assert checks that the output file exists (:150). The mock `claude` writes `cwd=$(pwd)` into the output (:46-50), and the output is not read.
- `tests/test_worktree_agents.bats:221` "worktree: CLAUDE.md is accessible after coder completes": the name promises that CLAUDE.md is readable after a coder run. No coder runs: the test checks readability (:229) and content (:232) right after `create_task_branch`, as "symlinks: CLAUDE.md is symlinked into worktree" (:72) already does.
- `tests/test_worktree_agents.bats:252` "hooks: lint/test commands point to work_dir in worktree mode": the test checks only whether `$wt_path` appears anywhere in settings.json (:272). `_build_push_command` (lib/hooks.sh:158) always writes `cd '<work_dir>' && git push ...` into the same file. The check therefore passes regardless of which paths the lint and test hook commands use. Line 272 is also a bare mid-test `[[ ]]` (task 211).
- `tests/test_worktree_cleanup.bats:156` "cleanup_stale_worktrees is no-op when worktrees disabled": the assertion checks that the task-1 directory exists (:169). The test never deletes the branch autopilot/task-1. `_maybe_cleanup_stale_entry` skips a task whose branch still exists (lib/worktree-cleanup.sh:126), so the directory remains regardless of what `_use_worktrees` (lib/worktree-cleanup.sh:87) returns.
- `tests/test_worktree_deps.bats:176` "deps: custom setup command runs after auto-detection": the test checks only that the custom marker exists (:182). The template commits only README.md (tests/helpers/test_template.bash:115-117), so the worktree has no dependency file. No auto-detected install runs, so the test cannot check whether the custom command runs after the installs. `install_worktree_deps` sets the order (lib/worktree-deps.sh:94-125).
- `tests/test_worktree_deps.bats:258` "deps: no install when AUTOPILOT_USE_WORKTREES=false": the assertions check the branch name (:270) and that `$marker` does not exist (:271). The npm mock `_mock_failing` (:34-41) never writes `$marker`. Also, `create_task_branch` (:260) runs before the test creates package.json (:262) and the mock (:265). The assertion at :271 therefore passes even if an install runs in direct mode.
- `tests/test_worktree_deps.bats:276` "deps: no install when no dependency files exist": the assertion checks only status 0 (:280). When no dependency files exist, `install_worktree_deps` returns 0 whether or not an installer ran.
- `tests/test_worktree_isolation.bats:121` "isolation: user working tree untouched through full cycle": the test runs only two ticks, pending to pr_open (:153-154) and reviewed to fixed (:163-164). It then checks user_file.txt and HEAD (:167-173) without a merge or advance.
- `tests/test_worktree_isolation.bats:295` "isolation: crash recovery cleans dirty worktree on retry": the test sets retry_count to 5 and AUTOPILOT_MAX_RETRIES to 5 (:299-300), so no retries remain. It checks that the task advances to task 2 (:316-317) and the worktree is removed (:319). When retries remain, the worktree stays in place, as "isolation: crash recovery preserves worktree during phase A retry" (:322) checks.
- `tests/test_worktree_isolation.bats:382` "compat: direct checkout merged cycle advances without worktree cleanup": the name promises that no worktree cleanup runs. The asserts check only status pending and current_task 2 (:398-399). No worktree directory exists, so nothing shows whether cleanup ran. In worktree mode `cleanup_task_worktree` (lib/worktree-cleanup.sh:21) removes a task directory through `_remove_worktree_dir`, with `git worktree remove` or by hand; in direct mode it returns at :25-27.

**Suggested path:**

Resolved when each test above fails when the behavior its name states is broken, or its name states what it checks. Change no other test.

- `test_worktree_agents.bats:141`: assert that the output contains `cwd=$TEST_PROJECT_DIR`, as :136 does for the worktree path.
- `test_worktree_agents.bats:221`: call `run_coder` with the cwd mock and the worktree path before the checks, or rename the test to say it checks CLAUDE.md after `create_task_branch`.
- `test_worktree_agents.bats:252`: assert on the lint and test hook commands themselves (for example read them from settings.json with `jq`) that they start with `cd '<wt_path>'`.
- `test_worktree_cleanup.bats:156`: before the call, remove the worktree, delete the branch autopilot/task-1 and recreate the directory, as :113-117 do in the test at :105. Then only the check for disabled worktrees prevents removal of the directory.
- `test_worktree_deps.bats:176`: add a package.json and an npm mock that appends to the same file as the custom command. Assert that the npm line comes before the custom command's line.
- `test_worktree_deps.bats:258`: create package.json and a marker-writing npm mock (`_mock_with_marker`, :23) before `create_task_branch`, then assert that the marker is absent.
- `test_worktree_deps.bats:276`: add `_mock_with_marker` mocks for npm, python3, bundle and go, and assert that no marker exists.
- `test_worktree_isolation.bats:121`: add the ticks from fixed to merged and from merged to pending, as "compat: direct checkout full cycle pending → reviewed → fixed → merged" (:402) does in direct mode. Alternatively, rename the test to state the two phases it checks.
- `test_worktree_isolation.bats:295`: use a name that says retries are exhausted.
- `test_worktree_isolation.bats:382`: create a directory at the task-1 worktree path before `_handle_merged` and assert that it still exists afterwards.

**Tests:** `tests/test_worktree_agents.bats`, `tests/test_worktree_cleanup.bats`, `tests/test_worktree_deps.bats`, `tests/test_worktree_isolation.bats`

- each listed test passes, and fails when the behavior it asserts is broken on purpose

## Task 226: Make the weak metrics CSV integration test check what its name says

**Class:** weak test
**Source:** correct-wording pass additions (2026-09-24). prose-check's `correct-for-unstated-value` rule flagged the comment at `tests/test_integration.bats:624`, inside this test.

**Objective:**

The test below can pass even if the behavior named in the test breaks. The findings come from reading the code on `origin/main` at `b78a85b` without running the test.

- `tests/test_integration.bats:582` "integration: metrics CSV has correct columns and non-negative values": the name implies that the test checks the columns of metrics.csv and phase_timing.csv and verifies that no value is negative. Only three checks can fail the test. They require that metrics.csv exists (616), that phase_timing.csv exists (633) and that no field in the last line of phase_timing.csv starts with `-` followed by a digit (648-655). The following column checks use bare mid-test `[[ ]]` lines (task 211):
  - the metrics.csv header contains `task_number` and `duration_minutes` (621-622);
  - the last metrics.csv line starts with "1," and ends with ",10,5,2,3" (627-628);
  - the phase_timing.csv header contains `implementing_sec` and `total_sec` (638-639);
  - the last phase_timing.csv line starts with "1," (644).

  `_METRICS_HEADER` has 11 columns and `_PHASE_HEADER` has 10 (`lib/metrics.sh:23-24`). The checks name two columns of each header and not their order. Nothing scans the metrics.csv line for a negative value. Today `_validate_int` (`lib/metrics.sh:84`) writes 0 for any value that is not all digits, so a change there would not fail this test.

**Suggested path:**

The test must fail if the behavior named in the test breaks. Otherwise, rename the test to state what it checks. Change no other test.

- `test_integration.bats:582`: use `[ ]` to compare each header with its full literal text. Check the last line of metrics.csv with `[ ]` or `[[ ]] || false`. Scan the last line of metrics.csv for negative values too, or name the test to say that it scans only phase_timing.csv.

**Tests:** `tests/test_integration.bats`

- The test passes. It fails if you remove a header column or deliberately write a negative value.
