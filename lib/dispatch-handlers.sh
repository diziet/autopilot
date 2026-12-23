#!/usr/bin/env bash
# Dispatch handler functions for each pipeline state.
# Split from dispatcher.sh to keep the file size down.
# Each handler drives one state transition per tick.

# Guard against double-sourcing.
[[ -n "${_AUTOPILOT_DISPATCH_HANDLERS_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_DISPATCH_HANDLERS_LOADED=1

# Source terminal state handlers and helpers.
# shellcheck source=lib/dispatch-helpers.sh
source "${BASH_SOURCE[0]%/*}/dispatch-helpers.sh"

# Source timer instrumentation for sub-step timing.
# shellcheck source=lib/timer.sh
source "${BASH_SOURCE[0]%/*}/timer.sh"

# Source PR status comment posting.
# shellcheck source=lib/pr-comments.sh
source "${BASH_SOURCE[0]%/*}/pr-comments.sh"

# Source test summary parsing for test count extraction.
# shellcheck source=lib/test-summary.sh
source "${BASH_SOURCE[0]%/*}/test-summary.sh"

# Source portable MD5 hashing (_compute_hash, _resolve_md5_cmd).
# shellcheck source=lib/hash.sh
source "${BASH_SOURCE[0]%/*}/hash.sh"

# Source rebase operations for mergeable status checking.
# shellcheck source=lib/rebase.sh
source "${BASH_SOURCE[0]%/*}/rebase.sh"

# Source diff-reduction module for oversized diff re-check.
# shellcheck source=lib/diff-reduction.sh
source "${BASH_SOURCE[0]%/*}/diff-reduction.sh"

# --- Task Content Hash Verification ---

# Warn if the task body has changed since the branch was created.
_check_task_content_hash() {
  local project_dir="$1"
  local task_number="$2"

  local stored_hash
  stored_hash="$(read_state "$project_dir" "task_content_hash")"
  [[ -n "$stored_hash" ]] || return 0

  local tasks_file
  tasks_file="$(detect_tasks_file "$project_dir")" || return 0

  local current_body
  current_body="$(extract_task "$tasks_file" "$task_number")" || return 0

  local current_hash
  current_hash="$(_compute_hash <<< "$current_body")"

  if [[ "$current_hash" != "$stored_hash" ]]; then
    log_msg "$project_dir" "WARNING" \
      "Task content changed since branch creation — task may have been renumbered"
  fi
}

# --- Token Usage Recording Helper ---

# Try to record token usage from the agent's saved JSON output.
_record_agent_usage() {
  local project_dir="$1"
  local task_number="$2"
  local agent_label="$3"
  local json_file="${project_dir}/.autopilot/logs/${agent_label}-task-${task_number}.json"
  record_claude_usage "$project_dir" "$task_number" "$agent_label" "$json_file"
}

# --- Branch Retry Strategy Helpers ---

# Phase A: On retries 1-2, check out the existing branch and push any unpushed commits.
_handle_branch_preserve() {
  local project_dir="$1"
  local task_number="$2"
  local branch_name
  branch_name="$(build_branch_name "$task_number")"

  log_msg "$project_dir" "INFO" \
    "Preserving branch ${branch_name} for retry — continuing from existing commits"

  # Resolve the working directory for Git operations.
  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number")"

  if ! _use_worktrees; then
    # In direct mode, check out the existing branch in project_dir.
    # Save .autopilot/state.json before checkout. If Git tracks the file,
    # the branch's version could overwrite the current pipeline state.
    local state_backup=""
    local state_file="${project_dir}/.autopilot/state.json"
    if [[ -f "$state_file" ]]; then
      state_backup="$(<"$state_file")"
    fi

    if ! git -C "$project_dir" checkout "$branch_name" 2>/dev/null; then
      if ! git -C "$project_dir" checkout --force "$branch_name" 2>/dev/null; then
        log_msg "$project_dir" "ERROR" \
          "Failed to checkout existing branch ${branch_name}"
        return 1
      fi
    fi

    # Restore the pipeline state in case Git overwrote it during checkout.
    if [[ -n "$state_backup" ]]; then
      echo "$state_backup" > "$state_file"
    fi
  fi

  # Push any unpushed commits so they're not lost.
  _push_unpushed_commits "$task_dir" "$branch_name"
}

# Return 0 if the task has an associated PR number in state.
_has_pr() {
  local pr_number
  pr_number="$(read_state "$1" "pr_number")"
  [[ -n "$pr_number" && "$pr_number" != "0" ]]
}

# Phase B: Delete the existing branch and reset on the first attempt or retries 3+.
# If the branch has an open PR, reset the branch to the target ref instead.
# GitHub automatically closes the PR when its head ref is deleted.
_handle_branch_reset() {
  local project_dir="$1"
  local task_number="$2"
  local retry_count="$3"

  local label="Stale"
  [[ "$retry_count" -ge 3 ]] && label="Phase B reset:"

  # Check if there's a PR for this branch — deleting would close it.
  if _has_pr "$project_dir"; then
    local pr_number
    pr_number="$(read_state "$project_dir" "pr_number")"
    log_msg "$project_dir" "WARNING" \
      "${label} branch has open PR #${pr_number} for task ${task_number} — resetting to target instead of deleting"
    _reset_branch_to_target "$project_dir" "$task_number"
    return
  fi

  log_msg "$project_dir" "WARNING" \
    "${label} branch found for task ${task_number} — resetting"
  if ! delete_task_branch "$project_dir" "$task_number"; then
    log_msg "$project_dir" "ERROR" \
      "Failed to delete branch for task ${task_number} — skipping branch creation"
    return 1
  fi
}

# Reset a task branch to the target ref without deleting it (preserves remote ref for PR).
# Postcondition: in direct mode, the working directory is left on the task branch
# (ready for coder); in worktree mode, the worktree is reset in place.
_reset_branch_to_target() {
  local project_dir="$1"
  local task_number="$2"
  local branch_name
  branch_name="$(build_branch_name "$task_number")"
  local target
  target="$(_resolve_checkout_target "$project_dir")"

  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number")"

  if ! _use_worktrees; then
    # In direct mode, check out the branch before resetting it.
    # Leave the branch checked out so _handle_pending finds it through
    # task_branch_exists and skips create_task_branch.
    git -C "$project_dir" checkout "$branch_name" 2>/dev/null || {
      log_msg "$project_dir" "ERROR" \
        "Failed to checkout ${branch_name} for reset"
      return 1
    }
  fi

  # Hard-reset to target so the branch starts fresh.
  # Prefer origin/<target> for up-to-date code; fall back to local <target>.
  local reset_ref="origin/${target}"
  if ! git -C "$task_dir" rev-parse --verify "$reset_ref" >/dev/null 2>&1; then
    reset_ref="$target"
  fi
  git -C "$task_dir" reset --hard "$reset_ref" 2>/dev/null || {
    log_msg "$project_dir" "ERROR" \
      "Failed to reset ${branch_name} to ${reset_ref}"
    return 1
  }

  # Force-push to update the remote ref without deleting it.
  git -C "$task_dir" push --force origin "$branch_name" 2>/dev/null || {
    log_msg "$project_dir" "ERROR" \
      "Failed to force-push reset branch ${branch_name}"
    return 1
  }
}

# Reopen a closed PR, for example after its branch was deleted and recreated.
_reopen_pr_if_closed() {
  local project_dir="$1"
  _has_pr "$project_dir" || return 0

  local pr_number
  pr_number="$(read_state "$project_dir" "pr_number")"
  _ensure_pr_open "$project_dir" "$pr_number" || true
}

# Push unpushed commits on the current branch to origin.
_push_unpushed_commits() {
  local project_dir="$1"
  local branch_name="$2"

  local unpushed
  unpushed="$(git -C "$project_dir" log "origin/${branch_name}..${branch_name}" \
    --oneline 2>/dev/null)" || true

  if [[ -n "$unpushed" ]]; then
    log_msg "$project_dir" "INFO" \
      "Pushing unpushed commits on ${branch_name} before retry"
    push_branch "$project_dir" 2>/dev/null || {
      log_msg "$project_dir" "WARNING" \
        "Failed to push unpushed commits on ${branch_name} — continuing anyway"
    }
  fi
}

# --- pending: read task, preflight, spawn coder ---

# In the pending state, read the next task, create the branch, and spawn the coder.
_handle_pending() {
  local project_dir="$1"
  local task_number
  task_number="$(read_state "$project_dir" "current_task")"

  # Find the tasks file and check whether all tasks are complete.
  local tasks_file
  tasks_file="$(detect_tasks_file "$project_dir")" || {
    log_msg "$project_dir" "ERROR" "No tasks file found"
    return 1
  }

  local total_tasks
  total_tasks="$(count_tasks "$tasks_file")"
  if [[ "$task_number" -gt "$total_tasks" ]]; then
    log_msg "$project_dir" "INFO" "All ${total_tasks} tasks completed"
    update_status "$project_dir" "completed" || true
    return 0
  fi

  # Run preflight checks on the first tick (retry_count == 0).
  local retry_count
  retry_count="$(get_retry_count "$project_dir")"
  if [[ "$retry_count" -eq 0 ]]; then
    _timer_start
    run_preflight "$project_dir" || return 1
    _timer_log "$project_dir" "preflight"
  fi

  # Extract the task body.
  local task_body
  task_body="$(extract_task "$tasks_file" "$task_number")" || {
    log_msg "$project_dir" "ERROR" "Failed to extract task ${task_number}"
    return 1
  }

  # The retry count determines how to handle an existing task branch.
  # In Phase A (retries 1-2), continue from the existing branch.
  # In Phase B (retries 3+), delete the branch and start over.
  # On the first attempt (retry 0), delete stale branches.
  if task_branch_exists "$project_dir" "$task_number"; then
    if [[ "$retry_count" -ge 1 && "$retry_count" -le 2 ]]; then
      _handle_branch_preserve "$project_dir" "$task_number" || return 1
    else
      _handle_branch_reset "$project_dir" "$task_number" "$retry_count" || return 1
    fi
  fi

  # Create the task branch if it doesn't already exist.
  if ! task_branch_exists "$project_dir" "$task_number"; then
    create_task_branch "$project_dir" "$task_number" || {
      log_msg "$project_dir" "ERROR" "Failed to create branch for task ${task_number}"
      return 1
    }
  fi

  # Reopen a closed PR, for example after its branch was deleted and recreated.
  _reopen_pr_if_closed "$project_dir"

  _timer_log "$project_dir" "branch setup"

  # Transition to implementing BEFORE draft PR — prevents next tick from
  # re-entering _handle_pending if draft PR creation is slow.
  # If _handle_pending exits unexpectedly after this point (before run_coder),
  # _handle_implementing → _handle_crash_recovery resets to pending on next tick.
  update_status "$project_dir" "implementing"

  # Try to push the branch and create a draft PR so others can see the work early.
  _push_and_create_draft_pr "$project_dir" "$task_number"
  _timer_log "$project_dir" "draft PR"

  # Compute and store a hash of the task body to detect changes.
  local task_hash
  task_hash="$(_compute_hash <<< "$task_body")"
  write_state "$project_dir" "task_content_hash" "$task_hash"

  # Record the task's start time for metrics.
  record_task_start "$project_dir" "$task_number"

  # Read completed task summaries for context.
  local completed_summary
  completed_summary="$(read_completed_summary "$project_dir")"

  # Read retry hints for retries (Phases A and B).
  local retry_hints=""
  if [[ "$retry_count" -ge 1 ]]; then
    retry_hints="$(_read_coder_retry_hints "$project_dir" "$task_number")"
  fi

  # Resolve the task's working directory (worktree or project_dir).
  local work_dir
  work_dir="$(resolve_task_dir "$project_dir" "$task_number")"
  if [[ ! -d "$work_dir" ]]; then
    log_msg "$project_dir" "ERROR" \
      "Work directory does not exist: ${work_dir}"
    return 1
  fi

  # Spawn the coder agent and wait for it to finish. This step can take a long time.
  # run_coder saves the JSON output to logs/coder-task-N.json so the fixer
  # can resume the session. This makes it safe to discard stdout here.
  # Capture stderr in last_error to detect network errors.
  local coder_exit=0
  run_coder "$project_dir" "$task_number" "$task_body" \
    "$completed_summary" "$retry_hints" "$retry_count" "$work_dir" \
    >/dev/null 2>"$(_last_error_file "$project_dir")" || coder_exit=$?
  _timer_log "$project_dir" "coder spawn"

  # Record token usage from the coder's output JSON.
  _record_agent_usage "$project_dir" "$task_number" "coder"

  _handle_coder_result "$project_dir" "$task_number" "$coder_exit"

  # On a soft pause, finish the current phase and stop before starting new work.
  check_soft_pause "$project_dir"
}

# Use the coder's exit status to determine the next state.
_handle_coder_result() {
  local project_dir="$1"
  local task_number="$2"
  local coder_exit="$3"

  # If the coder exits with a non-zero status, retry immediately without checking for a PR.
  if [[ "$coder_exit" -ne 0 ]]; then
    log_msg "$project_dir" "WARNING" \
      "Coder exited with code ${coder_exit} for task ${task_number} — retrying"
    _retry_or_diagnose "$project_dir" "$task_number" "implementing"
    return
  fi

  # Verify that the coder committed changes to the task branch.
  # In worktree mode, the task branch is checked out in the worktree, not in project_dir.
  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number")"
  local target_branch
  target_branch="$(_resolve_checkout_target "$project_dir")"
  local has_commits
  has_commits="$(git -C "$task_dir" log "${target_branch}..HEAD" \
    --oneline 2>/dev/null | head -1)" || true

  if [[ -z "$has_commits" ]]; then
    log_msg "$project_dir" "WARNING" \
      "No commits after coder for task ${task_number} — retrying"
    _retry_or_diagnose "$project_dir" "$task_number" "implementing"
    return
  fi

  # Remove retry hints after a successful coder run.
  _clean_coder_retry_hints "$project_dir" "$task_number"

  # Push any remaining commits. The stop hook may have missed the last one.
  push_branch "$task_dir" 2>/dev/null || true

  # Detect existing PR (draft created pre-coder, or coder-created).
  _timer_start
  local pr_url
  pr_url="$(detect_task_pr "$project_dir" "$task_number" 2>/dev/null)" || true

  if [[ -n "$pr_url" ]]; then
    log_msg "$project_dir" "INFO" \
      "Existing PR found for task ${task_number} — skipping push/create"
  else
    # Check if draft PR number is already in state (avoids duplicate creation).
    local existing_pr
    existing_pr="$(read_state "$project_dir" "pr_number")"
    if [[ -n "$existing_pr" && "$existing_pr" != "0" ]]; then
      log_msg "$project_dir" "INFO" \
        "PR #${existing_pr} already in state for task ${task_number} — pushing only"
      push_branch "$task_dir" 2>/dev/null || true
    else
      # The pipeline has primary responsibility for pushing the branch and creating the PR.
      pr_url="$(_pipeline_push_and_create_pr "$project_dir" "$task_number")" || true
    fi
  fi

  if [[ -z "$pr_url" ]]; then
    # Fall back to PR number from state (set during draft creation).
    local state_pr
    state_pr="$(read_state "$project_dir" "pr_number")"
    if [[ -z "$state_pr" || "$state_pr" == "0" ]]; then
      log_msg "$project_dir" "WARNING" \
        "Failed to create PR for task ${task_number} — retrying"
      _retry_or_diagnose "$project_dir" "$task_number" "implementing"
      return
    fi
  fi
  _timer_log "$project_dir" "push and PR creation"

  # Extract and store PR number from URL (or keep existing state value).
  local pr_number
  if [[ -n "$pr_url" ]]; then
    pr_number="$(_extract_pr_number "$pr_url")"
    write_state "$project_dir" "pr_number" "$pr_number"
  else
    pr_number="$(read_state "$project_dir" "pr_number")"
  fi

  # Check that the existing PR is still usable before proceeding.
  local pr_check=0
  _validate_pr_state "$project_dir" "$pr_number" || pr_check=$?
  if [[ "$pr_check" -eq 1 ]]; then
    log_msg "$project_dir" "INFO" \
      "PR #${pr_number} already merged — advancing to merged"
    record_phase_transition "$project_dir" "implementing"
    update_status "$project_dir" "merged"
    return
  elif [[ "$pr_check" -eq 2 ]]; then
    # Create a new PR because the closed PR could not be reopened.
    log_msg "$project_dir" "WARNING" \
      "PR #${pr_number} closed and cannot be reopened — creating new PR"
    write_state "$project_dir" "pr_number" "0"
    write_state "$project_dir" "draft_pr_number" ""
    local create_exit=0
    pr_url="$(_pipeline_push_and_create_pr "$project_dir" "$task_number")" \
      || create_exit=$?
    if [[ "$create_exit" -eq 0 && -n "$pr_url" ]]; then
      pr_number="$(_extract_pr_number "$pr_url")"
      write_state "$project_dir" "pr_number" "$pr_number"
    else
      log_msg "$project_dir" "WARNING" \
        "Failed to create replacement PR for task ${task_number} — retrying"
      _retry_or_diagnose "$project_dir" "$task_number" "implementing"
      return
    fi
  fi

  # Convert draft PR to ready now that coder is done.
  # Only call if the PR was our draft (stored before coder ran).
  local draft_pr
  draft_pr="$(read_state "$project_dir" "draft_pr_number")"
  if [[ -n "$draft_pr" && "$draft_pr" == "$pr_number" ]]; then
    _mark_pr_ready_with_retry "$project_dir" "$pr_number"
  fi

  # Run the test gate in the background while the reviewer runs.
  local branch_name
  branch_name="$(build_branch_name "$task_number")"
  run_test_gate_background "$project_dir" "$branch_name" >/dev/null
  _timer_log "$project_dir" "test gate launch"

  # Switch to pr_open immediately without waiting for the test gate.
  record_phase_transition "$project_dir" "implementing"
  update_status "$project_dir" "pr_open"

  # Spawn the reviewer immediately without waiting for the next cron tick.
  _trigger_reviewer_background "$project_dir"
}

# If mark_pr_ready fails, wait briefly and retry once before reporting failure.
_mark_pr_ready_with_retry() {
  local project_dir="$1"
  local pr_number="$2"

  if mark_pr_ready "$project_dir" "$pr_number"; then
    return 0
  fi

  log_msg "$project_dir" "WARNING" \
    "First mark_pr_ready attempt failed for PR #${pr_number} — retrying in 3s"
  sleep 3

  if mark_pr_ready "$project_dir" "$pr_number"; then
    log_msg "$project_dir" "INFO" \
      "mark_pr_ready succeeded on retry for PR #${pr_number}"
    return 0
  fi

  log_msg "$project_dir" "ERROR" \
    "Failed to convert draft PR #${pr_number} to ready after retry — merger may fail"
  return 1
}

# --- implementing: recover if the process exited while the coder was running ---

# Handle implementing state on a fresh tick — the coder process must have died.
_handle_implementing() { _handle_crash_recovery "$1" "implementing"; }

# --- test_fixing: re-run tests or spawn fix-tests agent ---

# In test_fixing, rerun the tests before spawning fix-tests. Changes on main may have fixed the failure.
_handle_test_fixing() {
  local project_dir="$1"
  local task_number pr_number
  { read -r task_number; read -r pr_number; } \
    < <(_read_task_and_pr "$project_dir")

  # Re-run tests in the task's working directory (worktree or project_dir).
  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number")"
  local test_exit=0
  run_test_gate "$task_dir" || test_exit=$?

  # Record the test suite's duration and counts.
  record_test_gate_metrics "$project_dir" "$task_dir" "$task_number" "$test_exit"

  if [[ "$test_exit" -eq "$TESTGATE_PASS" ]] || \
     [[ "$test_exit" -eq "$TESTGATE_SKIP" ]] || \
     [[ "$test_exit" -eq "$TESTGATE_ALREADY_VERIFIED" ]]; then
    log_msg "$project_dir" "INFO" "Tests pass now for task ${task_number}"
    reset_test_fix_retries "$project_dir"
    record_phase_transition "$project_dir" "test_fixing"
    update_status "$project_dir" "pr_open"
    _trigger_reviewer_background "$project_dir"
    return
  fi

  # Save the test output for the fixer and test-fixer prompts.
  # run_test_gate writes test_gate_output.log to task_dir, which may be a worktree.
  save_task_test_output "$project_dir" "$task_number" "$task_dir" || true

  # Check test fix retry budget.
  local test_fix_retries
  test_fix_retries="$(get_test_fix_retries "$project_dir")"
  local max_test_fix="${AUTOPILOT_MAX_TEST_FIX_RETRIES:-3}"

  if [[ "$test_fix_retries" -ge "$max_test_fix" ]]; then
    log_msg "$project_dir" "ERROR" \
      "Test fix retries exhausted (${test_fix_retries}/${max_test_fix}) for task ${task_number}"
    post_test_failure_comment "$project_dir" "$pr_number" "$test_exit" "$task_dir"
    _retry_or_diagnose "$project_dir" "$task_number" "test_fixing"
    return
  fi

  # Post a comment about the test failure before spawning the fix-tests agent.
  post_test_failure_comment "$project_dir" "$pr_number" "$test_exit" "$task_dir"

  # Spawn the fix-tests agent through the postfix module.
  # run_postfix_verification increments test_fix_retries.
  # Capture stderr to detect network errors.
  local postfix_exit=0
  run_postfix_verification "$project_dir" "$task_number" \
    "$pr_number" "" >/dev/null 2>"$(_last_error_file "$project_dir")" || postfix_exit=$?

  if [[ "$postfix_exit" -eq "$POSTFIX_PASS" ]]; then
    reset_test_fix_retries "$project_dir"
    record_phase_transition "$project_dir" "test_fixing"
    update_status "$project_dir" "pr_open"
    _trigger_reviewer_background "$project_dir"
  fi
  # If the tests still fail, stay in test_fixing and retry on the next tick.
  # Skip check_soft_pause here because retries to fix test failures belong
  # to the current phase of the task. A soft pause here would prevent
  # the retries from completing.
}

# --- pr_open: check background test gate, wait for review ---

# In pr_open, check whether the background test gate has finished and act on its result.
_handle_pr_open() {
  local project_dir="$1"

  # Verify the PR is still open before doing any work.
  local pr_number
  pr_number="$(read_state "$project_dir" "pr_number")"
  local pr_check=0
  _validate_pr_state "$project_dir" "$pr_number" || pr_check=$?
  if [[ "$pr_check" -eq 1 ]]; then
    log_msg "$project_dir" "INFO" \
      "PR #${pr_number} already merged externally — advancing to merged"
    record_phase_transition "$project_dir" "pr_open"
    update_status "$project_dir" "merged"
    return 0
  elif [[ "$pr_check" -eq 2 ]]; then
    log_msg "$project_dir" "WARNING" \
      "PR #${pr_number} closed and cannot be reopened — resetting to pending"
    write_state "$project_dir" "pr_number" "0"
    update_status "$project_dir" "pending"
    return 0
  fi

  # If there is no result file yet, the test gate is still running.
  if ! has_test_gate_result "$project_dir"; then
    log_msg "$project_dir" "DEBUG" \
      "Background test gate still running — staying in pr_open"
    return 0
  fi

  # Read the test gate result, then clear the result file.
  local test_result=0
  read_test_gate_result "$project_dir" || test_result=$?
  clear_test_gate_result "$project_dir"

  if [[ "$test_result" -eq "$TESTGATE_PASS" ]] || \
     [[ "$test_result" -eq "$TESTGATE_SKIP" ]] || \
     [[ "$test_result" -eq "$TESTGATE_ALREADY_VERIFIED" ]]; then
    log_msg "$project_dir" "INFO" \
      "Background test gate passed — staying in pr_open for review"
    return 0
  fi

  # Test gate failed or errored — save output, post comment, transition.
  local task_number pr_number
  { read -r task_number; read -r pr_number; } \
    < <(_read_task_and_pr "$project_dir")

  # Save the test output for the fixer and test-fixer prompts.
  save_task_test_output "$project_dir" "$task_number" || true

  post_test_failure_comment "$project_dir" "$pr_number" "$test_result"

  log_msg "$project_dir" "WARNING" \
    "Background test gate failed (code=${test_result}) — transitioning to test_fixing"
  record_phase_transition "$project_dir" "pr_open"
  update_status "$project_dir" "test_fixing"
}

# --- reviewed: check for clean reviews, spawn fixer if needed ---

# In reviewed, skip the fixer if all reviews are clean. Otherwise, spawn the fixer.
_handle_reviewed() {
  local project_dir="$1"
  local task_number pr_number
  { read -r task_number; read -r pr_number; } \
    < <(_read_task_and_pr "$project_dir")

  # Verify that the PR is still open before spawning the fixer.
  local pr_check=0
  _validate_pr_state "$project_dir" "$pr_number" || pr_check=$?
  if [[ "$pr_check" -eq 1 ]]; then
    log_msg "$project_dir" "INFO" \
      "PR #${pr_number} already merged externally — advancing to merged"
    record_phase_transition "$project_dir" "reviewed"
    update_status "$project_dir" "merged"
    return
  elif [[ "$pr_check" -eq 2 ]]; then
    # The closed PR could not be reopened. If the branch still exists, try to create a new PR.
    log_msg "$project_dir" "WARNING" \
      "PR #${pr_number} closed and cannot be reopened"
    write_state "$project_dir" "pr_number" "0"
    local branch_name
    branch_name="$(build_branch_name "$task_number")"
    local remote_sha
    remote_sha="$(fetch_remote_sha "$project_dir" "$branch_name")"
    if [[ -n "$remote_sha" ]]; then
      log_msg "$project_dir" "INFO" \
        "Branch ${branch_name} still exists — creating new PR"
      local pr_url=""
      local create_exit=0
      pr_url="$(_pipeline_push_and_create_pr "$project_dir" "$task_number")" \
        || create_exit=$?
      if [[ "$create_exit" -eq 0 && -n "$pr_url" ]]; then
        local new_pr
        new_pr="$(_extract_pr_number "$pr_url")"
        write_state "$project_dir" "pr_number" "$new_pr"
        update_status "$project_dir" "pr_open"
        _trigger_reviewer_background "$project_dir"
        return
      fi
    fi
    # Reset the status to pending if the branch is gone or PR creation failed.
    log_msg "$project_dir" "WARNING" \
      "Resetting to pending for task ${task_number}"
    update_status "$project_dir" "pending"
    return
  fi

  # Check whether all reviews reported no issues.
  if _all_reviews_clean_from_json "$project_dir" "$pr_number"; then
    log_msg "$project_dir" "INFO" \
      "All reviews clean for task ${task_number} — skipping fixer"
    record_phase_transition "$project_dir" "reviewed"
    update_status "$project_dir" "fixed"
    return
  fi

  # Record the remote SHA before the fixer runs so we can verify the push.
  local branch_name
  branch_name="$(build_branch_name "$task_number")"
  local sha_before
  sha_before="$(fetch_remote_sha "$project_dir" "$branch_name")"
  write_state "$project_dir" "sha_before_fix" "$sha_before"

  record_phase_transition "$project_dir" "reviewed"
  update_status "$project_dir" "fixing"

  # Verify that the task content has not changed since branch creation.
  _check_task_content_hash "$project_dir" "$task_number"

  # Resolve the task's working directory (worktree or project_dir).
  local work_dir
  work_dir="$(resolve_task_dir "$project_dir" "$task_number")"
  if [[ ! -d "$work_dir" ]]; then
    log_msg "$project_dir" "ERROR" \
      "Work directory does not exist: ${work_dir}"
    return 1
  fi

  # Spawn the fixer agent and wait for it to finish. Capture stderr to detect network errors.
  _timer_start
  local fixer_exit=0
  run_fixer "$project_dir" "$task_number" "$pr_number" "$work_dir" \
    >/dev/null 2>"$(_last_error_file "$project_dir")" || fixer_exit=$?
  _timer_log "$project_dir" "fixer spawn"

  # Record token usage from the fixer's output JSON.
  _record_agent_usage "$project_dir" "$task_number" "fixer"

  _handle_fixer_result "$project_dir" "$task_number" "$pr_number" "$fixer_exit"

  # On a soft pause, finish the current phase and stop before starting new work.
  check_soft_pause "$project_dir"
}

# If the stop hook failed to push, try pushing from the task directory.
# Try task_dir (the worktree) first and fall back to project_dir.
_attempt_fallback_push() {
  local task_dir="$1"
  local project_dir="$2"

  local push_dir="$task_dir"
  if [[ ! -d "$push_dir/.git" ]] && [[ ! -f "$push_dir/.git" ]]; then
    push_dir="$project_dir"
  fi

  log_msg "$project_dir" "INFO" \
    "Attempting fallback push from ${push_dir}"

  local push_err
  if push_err="$(cd "$push_dir" && git push --no-verify 2>&1)"; then
    log_msg "$project_dir" "INFO" "Fallback push output: ${push_err}"
  else
    log_msg "$project_dir" "WARNING" "Fallback push failed: ${push_err}"
  fi
}

# Verify the fixer's push, then run the post-fix tests.
# Skip the tests if the fixer produced no output.
_handle_fixer_result() {
  local project_dir="$1"
  local task_number="$2"
  local pr_number="$3"
  local fixer_exit="${4:-0}"

  local sha_before
  sha_before="$(read_state "$project_dir" "sha_before_fix")"
  local branch_name
  branch_name="$(build_branch_name "$task_number")"

  # Resolve the worktree path where postfix tests write artifacts.
  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number")"

  # Verify that the fixer pushed its commits.
  _timer_start
  local fixer_pushed=true
  if ! verify_fixer_push "$project_dir" "$branch_name" "$sha_before"; then
    fixer_pushed=false
    log_msg "$project_dir" "WARNING" \
      "Fixer did not push for task ${task_number}"

    # Try pushing explicitly from the worktree or project directory.
    _attempt_fallback_push "$task_dir" "$project_dir"

    # Verify the push again after the fallback attempt.
    if verify_fixer_push "$project_dir" "$branch_name" "$sha_before"; then
      fixer_pushed=true
      log_msg "$project_dir" "INFO" \
        "Fallback push succeeded for task ${task_number}"
    fi
  fi
  _timer_log "$project_dir" "push verification"

  # Skip postfix if the fixer added no commits to the remote branch.
  # If the SHA is unchanged, the merger would review stale code.
  if [[ "$fixer_pushed" = "false" ]]; then
    log_msg "$project_dir" "WARNING" \
      "Fixer produced no output (SHA unchanged) — skipping postfix verification"
    # Still post the fixer's result on the PR. Pass "skipped" so the comment
    # shows that postfix did not run and omits stale test gate artifacts.
    post_fixer_result_comment "$project_dir" "$pr_number" \
      "$sha_before" "skipped" "$task_number"
    # Count empty fixer runs against the main retry budget.
    # Reserve test_fix_retries for the fix-tests agent in postfix so empty
    # fixer runs do not reduce the retries available to fix test failures.
    _retry_or_diagnose "$project_dir" "$task_number" "fixing"
    return
  fi

  # Run the post-fix tests. Capture stderr to detect network errors.
  local postfix_exit=0
  run_postfix_verification "$project_dir" "$task_number" \
    "$pr_number" "$sha_before" >/dev/null 2>"$(_last_error_file "$project_dir")" || postfix_exit=$?
  _timer_log "$project_dir" "post-fix tests"
  # run_postfix_verification has already accumulated the test metrics.

  # Post the fixer's result as a PR comment.
  local is_tests_passed="false"
  [[ "$postfix_exit" -eq "$POSTFIX_PASS" ]] && is_tests_passed="true"
  post_fixer_result_comment "$project_dir" "$pr_number" \
    "$sha_before" "$is_tests_passed" "$task_number" "$task_dir"

  if [[ "$postfix_exit" -eq "$POSTFIX_PASS" ]]; then
    reset_fixer_retries "$project_dir"
    record_phase_transition "$project_dir" "fixing"
    update_status "$project_dir" "fixed"
  else
    # Tests still fail. Check whether any test fix retries remain.
    local test_fix_retries
    test_fix_retries="$(get_test_fix_retries "$project_dir")"
    local max_test_fix="${AUTOPILOT_MAX_TEST_FIX_RETRIES:-3}"
    if [[ "$test_fix_retries" -ge "$max_test_fix" ]]; then
      _retry_or_diagnose "$project_dir" "$task_number" "fixing"
    else
      record_phase_transition "$project_dir" "fixing"
      update_status "$project_dir" "reviewed"
    fi
  fi
}

# --- fixing: recover if the process crashed while the fixer ran ---

# If a new tick starts in fixing, retry the fixer first, then fall back to the full coder.
_handle_fixing() {
  local project_dir="$1"
  local task_number pr_number
  task_number="$(read_state "$project_dir" "current_task")"
  pr_number="$(read_state "$project_dir" "pr_number")"
  local max_fixer="${AUTOPILOT_MAX_FIXER_RETRIES:-1}"
  local fixer_retries
  fixer_retries="$(get_fixer_retries "$project_dir")"

  log_msg "$project_dir" "WARNING" \
    "Crash recovery: found fixing state on fresh tick for task ${task_number}"

  if [[ "$fixer_retries" -ge "$max_fixer" ]]; then
    # The fixer has no retries left. Use crash recovery to run the full coder.
    log_msg "$project_dir" "WARNING" \
      "Fixer retries exhausted (${fixer_retries}/${max_fixer}) — falling back to full coder"
    reset_fixer_retries "$project_dir"
    _retry_or_diagnose "$project_dir" "$task_number" "fixing"
    return
  fi

  # After the first fixer crash, return to reviewed to retry the fixer.
  increment_fixer_retries "$project_dir"
  log_msg "$project_dir" "INFO" \
    "Retrying as fixer (attempt $((fixer_retries + 1))/${max_fixer}) for task ${task_number}"
  _clear_reviewed_status "$project_dir" "$pr_number"
  update_status "$project_dir" "reviewed"
}

# --- Diff Reduction Helpers ---

# Check if the pipeline is in diff-reduction mode.
_is_diff_reduction_active() {
  local project_dir="$1"
  local active
  active="$(read_state "$project_dir" "diff_reduction_active")"
  [[ "$active" == "true" ]]
}

# Recheck the diff size after the fixer addresses the diff-reduction review comments.
_handle_diff_reduction_recheck() {
  local project_dir="$1"
  local pr_number="$2"
  local max_retries="${AUTOPILOT_MAX_DIFF_REDUCTION_RETRIES:-2}"
  local retry_count
  retry_count="$(get_diff_reduction_retries "$project_dir")"

  local check_rc=0
  check_diff_still_oversized "$project_dir" "$pr_number" || check_rc=$?

  if [[ "$check_rc" -eq 2 ]]; then
    # If gh fails, skip this tick without clearing the state.
    log_msg "$project_dir" "WARNING" \
      "Could not check diff size for PR #${pr_number} — will retry next tick"
    return
  fi

  if [[ "$check_rc" -eq 0 ]]; then
    # The diff is still too large. Check whether any retries remain.
    if [[ "$retry_count" -ge "$max_retries" ]]; then
      log_msg "$project_dir" "CRITICAL" \
        "Diff reduction retries exhausted (${retry_count}/${max_retries}) for PR #${pr_number} — pausing"
      _create_pause_file "$project_dir" \
        "Diff reduction failed after ${retry_count} attempts. Diff still oversized."
      write_state "$project_dir" "diff_reduction_active" ""
      reset_diff_reduction_retries "$project_dir"
      return
    fi
    # Return to pr_open for another diff-reduction review.
    log_msg "$project_dir" "WARNING" \
      "Diff still oversized after fix (attempt ${retry_count}/${max_retries}) — retrying diff-reduction"
    update_status "$project_dir" "pr_open"
    _trigger_reviewer_background "$project_dir"
    return
  fi

  # The diff is now under the limit. Clear the diff-reduction state and run a normal review.
  log_msg "$project_dir" "INFO" \
    "Diff reduced successfully — transitioning to pr_open for normal review"
  write_state "$project_dir" "diff_reduction_active" ""
  reset_diff_reduction_retries "$project_dir"
  update_status "$project_dir" "pr_open"
  _trigger_reviewer_background "$project_dir"
}

# --- fixed: tests pass, spawn merger ---

# In fixed, check for conflicts, verify the tests and start the merger.
_handle_fixed() {
  local project_dir="$1"
  local task_number pr_number
  { read -r task_number; read -r pr_number; } \
    < <(_read_task_and_pr "$project_dir")

  # If the fixer just addressed a diff-reduction review, re-check diff size.
  if _is_diff_reduction_active "$project_dir"; then
    _handle_diff_reduction_recheck "$project_dir" "$pr_number"
    return
  fi

  # Check for conflicts before merging and try to rebase automatically.
  _timer_start
  if ! resolve_pre_merge_conflicts "$project_dir" "$task_number" \
    "$pr_number"; then
    log_msg "$project_dir" "WARNING" \
      "Pre-merge conflict resolution failed for task ${task_number}"
    # Clear the clean-review status so the fixer runs on the next tick.
    # Otherwise, _handle_reviewed would skip the fixer and the status
    # would alternate indefinitely between fixed and reviewed.
    _clear_reviewed_status "$project_dir" "$pr_number"
    update_status "$project_dir" "reviewed"
    return
  fi
  _timer_log "$project_dir" "pre-merge conflict check"

  # Skip pre-merge tests if the fixer already verified this SHA.
  if ! _run_pre_merge_tests "$project_dir" "$task_number"; then
    return
  fi

  # Extract the task description for the merger.
  local tasks_file
  tasks_file="$(detect_tasks_file "$project_dir")" || true
  local task_description=""
  if [[ -n "$tasks_file" ]]; then
    task_description="$(extract_task "$tasks_file" "$task_number")" || true
  fi

  update_status "$project_dir" "merging"

  record_phase_transition "$project_dir" "fixed"

  # Start the merger agent and wait for it to finish.
  _timer_start
  local merger_exit=0
  run_merger "$project_dir" "$task_number" "$pr_number" \
    "$task_description" || merger_exit=$?
  _timer_log "$project_dir" "merger spawn"

  # Record token usage from the merger's output JSON.
  _record_agent_usage "$project_dir" "$task_number" "merger"

  _handle_merger_result "$project_dir" "$task_number" \
    "$pr_number" "$merger_exit"

  # A soft pause stops the pipeline after this phase, before new work starts.
  check_soft_pause "$project_dir"
}

# Run pre-merge tests unless the current SHA has already been verified.
_run_pre_merge_tests() {
  local project_dir="$1"
  local task_number="$2"

  # Resolve effective working directory (worktree path or project_dir).
  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number")"

  # Skip pre-merge tests if the fixer's post-fix verification passed at this SHA.
  if is_sha_verified "$task_dir"; then
    log_msg "$project_dir" "INFO" \
      "Tests already verified at current SHA — skipping pre-merge test run for task ${task_number}"
    return 0
  fi

  # SHA doesn't match or no flag — run tests before merging.
  log_msg "$project_dir" "INFO" \
    "SHA not verified — running pre-merge test gate for task ${task_number}"

  local test_exit=0
  run_test_gate "$task_dir" || test_exit=$?

  # Record the test suite duration and test counts.
  record_test_gate_metrics "$project_dir" "$task_dir" "$task_number" "$test_exit"

  case "$test_exit" in
    "$TESTGATE_PASS"|"$TESTGATE_SKIP"|"$TESTGATE_ALREADY_VERIFIED")
      return 0
      ;;
    "$TESTGATE_FAIL")
      log_msg "$project_dir" "WARNING" \
        "Pre-merge tests failed for task ${task_number} — returning to test_fixing"
      update_status "$project_dir" "test_fixing"
      return 1
      ;;
    *)
      log_msg "$project_dir" "ERROR" \
        "Pre-merge test gate error for task ${task_number}"
      _retry_or_diagnose "$project_dir" "$task_number" "fixed"
      return 1
      ;;
  esac
}

# --- merging: merger running, with crash recovery ---

# In merging, continue an active merge retry. Otherwise, run crash recovery.
_handle_merging() {
  local project_dir="$1"
  local merge_count
  merge_count="$(get_merge_retries "$project_dir")"

  if [[ "$merge_count" -gt 0 ]]; then
    # A merge retry is in progress. Continue retrying and skip crash recovery.
    local task_number pr_number
    task_number="$(read_state "$project_dir" "current_task")"
    pr_number="$(read_state "$project_dir" "pr_number")"
    log_msg "$project_dir" "INFO" \
      "Merge retry in progress (${merge_count} attempts) — retrying merge for PR #${pr_number}"
    _retry_merge_or_fallback "$project_dir" "$task_number" "$pr_number"
    return
  fi

  _handle_crash_recovery "$project_dir" "merging"
}

# Merge on approval, write hints on rejection and retry the merge on error.
# If the make merge gate fails, return to the fixer.
_handle_merger_result() {
  local project_dir="$1"
  local task_number="$2"
  local pr_number="$3"
  local merger_exit="$4"

  _timer_start
  case "$merger_exit" in
    "$MERGER_APPROVE")
      # Verify that the PR was merged before changing the status.
      if ! _verify_pr_merged "$project_dir" "$pr_number"; then
        log_msg "$project_dir" "ERROR" \
          "Merger reported APPROVE but PR #${pr_number} is not merged — resetting to pending"
        update_status "$project_dir" "pending"
        return
      fi
      _timer_log "$project_dir" "merge verification"
      log_msg "$project_dir" "INFO" \
        "PR #${pr_number} verified merged for task ${task_number}"
      update_status "$project_dir" "merged"
      ;;
    "$MERGER_REJECT")
      _timer_log "$project_dir" "merge verification"
      log_msg "$project_dir" "WARNING" \
        "Merger rejected PR #${pr_number} — feeding diagnosis to next fixer"
      update_status "$project_dir" "reviewed"
      ;;
    "$MERGER_GATE_FAILED")
      _timer_log "$project_dir" "merge verification"
      _handle_merge_gate_failure "$project_dir" "$task_number" "$pr_number"
      ;;
    *)
      _timer_log "$project_dir" "merge verification"
      log_msg "$project_dir" "ERROR" \
        "Merger error for PR #${pr_number} (exit=${merger_exit})"
      _retry_merge_or_fallback "$project_dir" "$task_number" "$pr_number"
      ;;
  esac
}

# If the make merge gate fails, return the PR to the fixer with the make merge
# output as diagnosis hints. Each gate failure uses one task retry. When retries
# run out, run diagnosis to prevent an endless loop between the fixer and merger.
_handle_merge_gate_failure() {
  local project_dir="$1"
  local task_number="$2"
  local pr_number="$3"
  local max_retries="${AUTOPILOT_MAX_RETRIES:-5}"

  reset_merge_retries "$project_dir"

  local retry_count
  retry_count="$(get_retry_count "$project_dir")"
  if [[ "$retry_count" -ge "$max_retries" ]]; then
    _exhaust_retries "$project_dir" "$task_number" "merging"
    return
  fi

  write_diagnosis_hints "$project_dir" "$task_number" \
    "$(build_make_merge_gate_hints "$project_dir" "$task_number" "$pr_number")"
  increment_retry "$project_dir"
  log_msg "$project_dir" "WARNING" \
    "make merge gate failed for PR #${pr_number} — returning to the fixer (retry $((retry_count + 1))/${max_retries})"

  # A clean-review record would make _handle_reviewed skip the fixer.
  _clear_reviewed_status "$project_dir" "$pr_number"
  update_status "$project_dir" "reviewed"
}

# Check if the last failure output contains a "still a draft" error message.
_is_draft_merge_error() {
  local project_dir="$1"
  local recent_output
  recent_output="$(_get_recent_failure_output "$project_dir")" || true
  [[ -n "$recent_output" ]] || return 1
  [[ "$recent_output" == *"still a draft"* ]] || \
    [[ "$recent_output" == *"is still a draft"* ]] || \
    [[ "$recent_output" == *"Draft"*"pull request"* ]]
}

# Use gh pr ready to mark a draft PR as ready for review.
_convert_draft_to_ready() {
  local project_dir="$1"
  local pr_number="$2"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"

  local repo
  repo="$(get_repo_slug "$project_dir")" || {
    log_msg "$project_dir" "ERROR" \
      "Could not determine repo slug for draft conversion of PR #${pr_number}"
    return 1
  }

  log_msg "$project_dir" "WARNING" \
    "PR #${pr_number} is still a draft — converting to ready"
  if timeout "$timeout_gh" gh pr ready "$pr_number" \
    --repo "$repo" 2>/dev/null; then
    log_msg "$project_dir" "INFO" \
      "Successfully converted draft PR #${pr_number} to ready"
    sleep 3
    return 0
  fi

  log_msg "$project_dir" "ERROR" \
    "Failed to convert draft PR #${pr_number} to ready via gh pr ready"
  return 1
}

# Retry the merge operation before falling back to _retry_or_diagnose.
_retry_merge_or_fallback() {
  local project_dir="$1"
  local task_number="$2"
  local pr_number="$3"
  local max_merge_retries="${AUTOPILOT_MAX_MERGE_RETRIES:-3}"
  local merge_retry_delay="${AUTOPILOT_MERGE_RETRY_DELAY:-5}"

  # If the last failure was a "still a draft" error, mark the PR as ready for review.
  # If that succeeds, reset the merge retries without counting the failure
  # against the main retry limit.
  if _is_draft_merge_error "$project_dir"; then
    if _convert_draft_to_ready "$project_dir" "$pr_number"; then
      reset_merge_retries "$project_dir"
      update_status "$project_dir" "merging"
      return
    fi
    # If conversion fails, continue with the normal retry logic.
    log_msg "$project_dir" "ERROR" \
      "Failed to convert draft PR #${pr_number} to ready — falling through"
  fi

  local merge_count
  merge_count="$(get_merge_retries "$project_dir")"

  if [[ "$merge_count" -ge "$max_merge_retries" ]]; then
    log_msg "$project_dir" "ERROR" \
      "Merge retries exhausted (${merge_count}/${max_merge_retries}) for PR #${pr_number} — falling back to retry_or_diagnose"
    reset_merge_retries "$project_dir"
    _retry_or_diagnose "$project_dir" "$task_number" "merging"
    return
  fi

  # Ensure the PR is still open — reopen if closed, short-circuit if merged.
  if ! _ensure_pr_open "$project_dir" "$pr_number"; then
    log_msg "$project_dir" "INFO" \
      "PR #${pr_number} already merged — skipping merge retry"
    reset_merge_retries "$project_dir"
    update_status "$project_dir" "merged"
    return
  fi

  # If the status is UNKNOWN, wait for GitHub to compute mergeability.
  local mergeable_status
  mergeable_status="$(_wait_for_mergeable "$project_dir" "$pr_number")"

  # If the PR has conflicts, try to rebase automatically before merging.
  if [[ "$mergeable_status" == "$PR_MERGEABLE_CONFLICTING" ]]; then
    log_msg "$project_dir" "WARNING" \
      "PR #${pr_number} has conflicts — attempting auto-rebase before merge retry"
    if ! resolve_pre_merge_conflicts "$project_dir" "$task_number" "$pr_number"; then
      log_msg "$project_dir" "WARNING" \
        "Auto-rebase failed for PR #${pr_number} — skipping merge attempt"
      increment_merge_retries "$project_dir"
      update_status "$project_dir" "merging"
      return
    fi
  fi

  # Attempt the merge.
  increment_merge_retries "$project_dir"
  log_msg "$project_dir" "INFO" \
    "Retrying merge for PR #${pr_number} (attempt $((merge_count + 1))/${max_merge_retries})"

  sleep "$merge_retry_delay"

  local merge_rc=0
  merge_task_pr "$project_dir" "$task_number" "$pr_number" || merge_rc=$?
  if [[ "$merge_rc" -eq 0 ]] && _verify_pr_merged "$project_dir" "$pr_number"; then
    log_msg "$project_dir" "INFO" \
      "Merge retry succeeded for PR #${pr_number}"
    reset_merge_retries "$project_dir"
    update_status "$project_dir" "merged"
    return
  fi
  if [[ "$merge_rc" -eq "$MAKE_MERGE_GATE_FAILED" ]]; then
    _handle_merge_gate_failure "$project_dir" "$task_number" "$pr_number"
    return
  fi

  # The merge retry failed. Stay in merging to retry on the next tick.
  log_msg "$project_dir" "WARNING" \
    "Merge retry failed for PR #${pr_number} — will retry next tick"
  update_status "$project_dir" "merging"
}

# Ensure a PR is open and not a draft; reopen if closed, convert if draft.
# Returns 0 if PR is open (already open or successfully reopened).
# Returns 1 if PR is already merged.
# Returns 2 if PR is closed and reopen failed.
_ensure_pr_open() {
  local project_dir="$1"
  local pr_number="$2"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"

  local repo
  repo="$(get_repo_slug "$project_dir")" || {
    log_msg "$project_dir" "WARNING" \
      "Could not determine repo slug for PR state check on PR #${pr_number}"
    return 0
  }

  local pr_json
  pr_json="$(timeout "$timeout_gh" gh pr view "$pr_number" \
    --repo "$repo" --json state,isDraft \
    --jq '{state: .state, isDraft: .isDraft}' 2>/dev/null)" || {
    log_msg "$project_dir" "WARNING" \
      "Failed to check PR state for PR #${pr_number} — proceeding optimistically"
    return 0
  }

  local pr_state is_draft
  pr_state="$(echo "$pr_json" | jq -r '.state // empty' 2>/dev/null)" || true
  is_draft="$(echo "$pr_json" | jq -r '.isDraft // false' 2>/dev/null)" || true

  if [[ "$pr_state" == "MERGED" ]]; then
    log_msg "$project_dir" "INFO" \
      "PR #${pr_number} is already merged"
    return 1
  fi

  if [[ "$pr_state" == "CLOSED" ]]; then
    log_msg "$project_dir" "WARNING" \
      "PR #${pr_number} is closed — attempting to reopen"
    if timeout "$timeout_gh" gh pr reopen "$pr_number" \
      --repo "$repo" 2>/dev/null; then
      log_msg "$project_dir" "INFO" \
        "Successfully reopened PR #${pr_number}"
    else
      log_msg "$project_dir" "ERROR" \
        "Failed to reopen PR #${pr_number} — PR is dead"
      return 2
    fi
  fi

  # Mark a draft PR as ready for review.
  if [[ "$is_draft" == "true" ]]; then
    _convert_draft_to_ready "$project_dir" "$pr_number" || {
      log_msg "$project_dir" "WARNING" \
        "Could not convert draft PR #${pr_number} to ready — proceeding"
    }
  fi
}

# If the status is UNKNOWN, wait for GitHub to compute mergeability.
# Print the resulting status (CLEAN, CONFLICTING, or UNKNOWN).
_wait_for_mergeable() {
  local project_dir="$1"
  local pr_number="$2"
  local max_wait="${AUTOPILOT_MERGE_WAIT_TIMEOUT:-30}"
  local poll_interval="${AUTOPILOT_MERGE_POLL_INTERVAL:-5}"

  local status
  status="$(check_pr_mergeable "$project_dir" "$pr_number")"

  if [[ "$status" != "$PR_MERGEABLE_UNKNOWN" ]]; then
    echo "$status"
    return 0
  fi

  log_msg "$project_dir" "INFO" \
    "PR #${pr_number} mergeable status is UNKNOWN — polling up to ${max_wait}s"

  local elapsed=0
  while [[ "$elapsed" -lt "$max_wait" ]]; do
    sleep "$poll_interval"
    elapsed=$(( elapsed + poll_interval ))
    status="$(check_pr_mergeable "$project_dir" "$pr_number")"
    if [[ "$status" != "$PR_MERGEABLE_UNKNOWN" ]]; then
      log_msg "$project_dir" "INFO" \
        "PR #${pr_number} mergeable status resolved to ${status} after ${elapsed}s"
      echo "$status"
      return 0
    fi
  done

  log_msg "$project_dir" "WARNING" \
    "PR #${pr_number} mergeable status still UNKNOWN after ${max_wait}s — proceeding with merge attempt"
  echo "$PR_MERGEABLE_UNKNOWN"
}
