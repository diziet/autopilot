#!/usr/bin/env bash
# Dispatch helper functions and terminal state handlers.
# Split from dispatch-handlers.sh: _handle_merged, _handle_completed,
# retry/diagnosis logic, PR number extraction, clean review checks,
# and background reviewer triggering.

# Prevent the shell from sourcing this file twice.
[[ -n "${_AUTOPILOT_DISPATCH_HELPERS_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_DISPATCH_HELPERS_LOADED=1

# Source timer instrumentation for sub-step timing.
# shellcheck source=lib/timer.sh
source "${BASH_SOURCE[0]%/*}/timer.sh"

# Source stderr capture helper for idle pull.
# shellcheck source=lib/gh.sh
source "${BASH_SOURCE[0]%/*}/gh.sh"

# Source network error detection for retry logic.
# shellcheck source=lib/network-errors.sh
source "${BASH_SOURCE[0]%/*}/network-errors.sh"

# Source performance summary posting.
# shellcheck source=lib/perf-summary.sh
source "${BASH_SOURCE[0]%/*}/perf-summary.sh"

# Source worktree cleanup helpers.
# shellcheck source=lib/worktree-cleanup.sh
source "${BASH_SOURCE[0]%/*}/worktree-cleanup.sh"

# Source PR comment helpers (session summary).
# shellcheck source=lib/pr-comments.sh
source "${BASH_SOURCE[0]%/*}/pr-comments.sh"

# --- State Reading Helpers ---

# Read current_task and pr_number from state in a single jq call.
# Callers read both values with { read -r task_number; read -r pr_number; } < <(...)
_read_task_and_pr() {
  local project_dir="$1"
  read_state_multi "$project_dir" "current_task" "pr_number"
}

# --- merged: record metrics, generate summary, advance task ---

# In merged, acquire the finalize lock, record metrics and advance to the next task.
_handle_merged() {
  local project_dir="$1"

  # Acquire the finalize lock so concurrent ticks cannot advance the task twice.
  if ! acquire_lock "$project_dir" "finalize"; then
    log_msg "$project_dir" "WARNING" \
      "Finalize lock held by another tick — skipping _handle_merged"
    return 0
  fi

  # Proceed only if the status is still merged. Another code path may have
  # changed the status without acquiring the finalize lock.
  local current_status
  current_status="$(read_state "$project_dir" "status")"
  if [[ "$current_status" != "merged" ]]; then
    log_msg "$project_dir" "WARNING" \
      "Status already changed to ${current_status} — skipping duplicate finalize"
    release_lock "$project_dir" "finalize"
    return 0
  fi

  # Release the lock whether finalization succeeds or fails.
  local finalize_rc=0
  _finalize_merged_task "$project_dir" || finalize_rc=$?
  release_lock "$project_dir" "finalize"

  # On a soft pause, finish the current merge and stop before the next task.
  if [[ "$finalize_rc" -eq 0 ]]; then
    check_soft_pause "$project_dir"
  fi

  return "$finalize_rc"
}

# Record metrics, generate the summary and advance to the next task.
_finalize_merged_task() {
  local project_dir="$1"
  local task_number pr_number
  { read -r task_number; read -r pr_number; } \
    < <(_read_task_and_pr "$project_dir")

  # Verify the PR was merged before any side effects (fail-safe).
  if ! _verify_pr_merged "$project_dir" "$pr_number"; then
    log_msg "$project_dir" "ERROR" \
      "PR #${pr_number} not verified as merged — resetting task ${task_number} to pending"
    update_status "$project_dir" "pending"
    return 0
  fi

  # Record phase transition from merging.
  record_phase_transition "$project_dir" "merging"

  # Fetch repo slug for metrics.
  local repo
  repo="$(get_repo_slug "$project_dir")" || repo=""

  # Record task completion metrics.
  _timer_start
  record_task_complete "$project_dir" "$task_number" \
    "$pr_number" "$repo" "merged" || {
    log_msg "$project_dir" "WARNING" \
      "Failed to record metrics for task ${task_number}"
  }

  # Record phase timing.
  record_phase_durations "$project_dir" "$task_number" "$pr_number" || {
    log_msg "$project_dir" "WARNING" \
      "Failed to record phase durations for task ${task_number}"
  }
  _timer_log "$project_dir" "metrics recording"

  # Generate the task summary in the background.
  local task_title=""
  task_title="$(resolve_task_title "$project_dir" "$task_number")" || true
  generate_task_summary_bg "$project_dir" "$task_number" \
    "$pr_number" "$task_title"
  _timer_log "$project_dir" "summary generation"

  # Post the performance summary in the background.
  post_performance_summary_bg "$project_dir" "$task_number" "$pr_number"

  # Try to post the agent session summary as a comment without blocking.
  post_session_summary_comment "$project_dir" "$pr_number" "$task_number"

  # Check whether a previous background spec review has finished.
  check_spec_review_completion "$project_dir" || true

  # Launch spec review asynchronously if interval reached.
  if should_run_spec_review "$task_number"; then
    log_msg "$project_dir" "INFO" \
      "Launching async spec compliance review after task ${task_number}"
    run_spec_review_async "$project_dir" "$task_number" || {
      log_msg "$project_dir" "WARNING" \
        "Failed to launch async spec review for task ${task_number}"
    }
  fi

  # All data has been extracted. Try to remove the worktree.
  cleanup_task_worktree "$project_dir" "$task_number" || \
    log_msg "$project_dir" "WARNING" \
      "Worktree cleanup failed for task ${task_number}"

  _advance_task "$project_dir" "$task_number"

  # Clean up stale worktrees after _advance_task, so the cleanup sees the new
  # current_task.
  cleanup_stale_worktrees "$project_dir" || \
    log_msg "$project_dir" "WARNING" \
      "Stale worktree cleanup failed after task ${task_number}"

  # Pull the latest changes from main so the next task branches from updated code.
  local new_status
  new_status="$(read_state "$project_dir" "status")"
  if [[ "$new_status" == "pending" ]]; then
    _pull_main_after_merge "$project_dir"
  fi
}

# Pull the latest changes from main so the next task branches from updated code.
_pull_main_after_merge() {
  local project_dir="$1"
  local target
  target="$(_resolve_checkout_target "$project_dir")"

  if ! git -C "$project_dir" checkout "$target" 2>/dev/null; then
    log_msg "$project_dir" "WARNING" \
      "Failed to checkout ${target} after merge — next task may branch from stale code"
    return 0
  fi

  if ! git -C "$project_dir" pull --ff-only origin "$target" 2>/dev/null; then
    log_msg "$project_dir" "WARNING" \
      "Failed to pull ${target} after merge — next task may branch from stale code"
    return 0
  fi

  log_msg "$project_dir" "INFO" \
    "Pulled latest ${target} after merge — ready for next task"
}

# Advance current_task and set the status to pending or completed.
_advance_task() {
  local project_dir="$1"
  local task_number="$2"

  # Guard: re-check status is still merged before advancing.
  local current_status
  current_status="$(read_state "$project_dir" "status")"
  if [[ "$current_status" != "merged" ]]; then
    log_msg "$project_dir" "WARNING" \
      "advance_task: status is ${current_status}, not merged — aborting advance"
    return 0
  fi

  local next_task=$(( task_number + 1 ))
  write_state_num "$project_dir" "current_task" "$next_task"
  _reset_all_counters "$project_dir"
  _clear_task_state "$project_dir"

  log_msg "$project_dir" "INFO" \
    "Task ${task_number} complete — advancing to task ${next_task}"

  # Check if all tasks are done.
  local tasks_file_check
  tasks_file_check="$(detect_tasks_file "$project_dir")" || true
  if [[ -n "$tasks_file_check" ]]; then
    local total_tasks
    total_tasks="$(count_tasks "$tasks_file_check")"
    if [[ "$next_task" -gt "$total_tasks" ]]; then
      update_status "$project_dir" "completed"
      return
    fi
  fi

  update_status "$project_dir" "pending"
}

# --- completed: terminal state ---

# After the idle interval, pull from origin main to detect tasks added remotely.
_maybe_pull_idle_repo() {
  local project_dir="$1"
  local interval="${AUTOPILOT_IDLE_PULL_INTERVAL:-300}"
  local timestamp_file="${project_dir}/.autopilot/last-idle-pull"

  # Read the last pull time in seconds since the epoch. Use 0 if the file is missing or unreadable.
  local last_pull=0
  if [[ -f "$timestamp_file" ]]; then
    last_pull="$(<"$timestamp_file")" 2>/dev/null || last_pull=0
  fi

  local now
  now="$(date +%s)"

  # Skip the pull if the interval has not elapsed.
  if (( now - last_pull < interval )); then
    return 0
  fi

  local target_branch
  target_branch="$(_resolve_checkout_target "$project_dir")"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"

  log_msg "$project_dir" "INFO" "Idle pull: checking for updates on ${target_branch}"

  # Use fetch+merge instead of pull to avoid merging into a wrong branch
  # if the working directory is on a stale task branch.
  if _run_with_stderr_capture "$project_dir" --level WARNING \
       timeout "$timeout_gh" git -C "$project_dir" fetch origin "$target_branch" && \
     git -C "$project_dir" merge --ff-only "origin/$target_branch" 2>/dev/null; then
    log_msg "$project_dir" "INFO" "Idle pull: updated to latest ${target_branch}"
  else
    log_msg "$project_dir" "WARNING" "Idle pull: git pull failed — continuing"
  fi

  # Update the timestamp whether the pull succeeds or fails.
  echo "$now" > "$timestamp_file"
}

# In completed, scan the tasks file again and resume if it contains new tasks.
_handle_completed() {
  local project_dir="$1"

  # Try to pull new changes from remote before checking for new tasks.
  _maybe_pull_idle_repo "$project_dir"

  local current_task
  current_task="$(read_state "$project_dir" "current_task")"

  # Treat an empty or non-numeric current_task as corrupted state.
  if [[ ! "$current_task" =~ ^[0-9]+$ ]]; then
    log_msg "$project_dir" "ERROR" \
      "Invalid current_task value '${current_task}' in completed state"
    return 0
  fi

  local tasks_file
  if ! tasks_file="$(detect_tasks_file "$project_dir" 2>/dev/null)"; then
    # Check common paths to distinguish a missing tasks file from a detection error.
    if [[ -n "${AUTOPILOT_TASKS_FILE:-}" && \
          -e "${project_dir}/${AUTOPILOT_TASKS_FILE}" ]]; then
      log_msg "$project_dir" "ERROR" \
        "Tasks file exists but detect_tasks_file failed — possible permission error"
      return 0
    fi
    log_msg "$project_dir" "INFO" "Pipeline completed — all tasks done"
    return 0
  fi

  local total_tasks
  total_tasks="$(count_tasks "$tasks_file")"

  # Guard against non-numeric total_tasks (unparseable tasks file).
  if [[ ! "$total_tasks" =~ ^[0-9]+$ ]]; then
    log_msg "$project_dir" "ERROR" \
      "Invalid total_tasks value '${total_tasks}' from tasks file"
    return 0
  fi

  # Resume only if total_tasks exceeds the count recorded when the pipeline
  # last entered the completed state.
  local completed_at
  completed_at="$(read_state "$project_dir" "completed_at_total")"
  if [[ "$completed_at" =~ ^[0-9]+$ ]] \
     && [[ "$total_tasks" -le "$completed_at" ]]; then
    log_msg "$project_dir" "INFO" "Pipeline completed — all tasks done"
    return 0
  fi

  if [[ "$current_task" -le "$total_tasks" ]]; then
    log_msg "$project_dir" "INFO" \
      "New tasks detected (current=${current_task}, total=${total_tasks}) — resuming pipeline"
    update_status "$project_dir" "pending"
    return 0
  fi

  # Record high-water mark so we don't re-check the same total.
  write_state_num "$project_dir" "completed_at_total" "$total_tasks"
  log_msg "$project_dir" "INFO" "Pipeline completed — all tasks done"
}

# --- Counter Reset Helper ---

# Reset all retry and phase counters for a task transition.
_reset_all_counters() {
  local project_dir="$1"
  reset_retry "$project_dir"
  reset_test_fix_retries "$project_dir"
  reset_fixer_retries "$project_dir"
  reset_merge_retries "$project_dir"
  reset_network_retries "$project_dir"
  clear_network_cooldown "$project_dir"
  reset_phase_durations "$project_dir"
}

# Clear per-task PR and coder state so the next task does not inherit it.
_clear_task_state() {
  local project_dir="$1"
  write_state "$project_dir" "pr_number" ""
  write_state "$project_dir" "draft_pr_number" ""
  write_state "$project_dir" "sha_before_fix" ""
  write_state "$project_dir" "task_content_hash" ""
  write_state "$project_dir" "task_started_at" ""
  write_state "$project_dir" "reviewer_retry_count" "0"
}

# --- Crash Recovery / Retry Helpers ---

# Handle crash recovery for any state where the agent process died mid-run.
_handle_crash_recovery() {
  local project_dir="$1"
  local state_name="$2"
  local task_number
  task_number="$(read_state "$project_dir" "current_task")"

  log_msg "$project_dir" "WARNING" \
    "Crash recovery: found ${state_name} state on fresh tick for task ${task_number}"
  _retry_or_diagnose "$project_dir" "$task_number" "$state_name"
}

# Retry the current task or run diagnosis if no retries remain.
_retry_or_diagnose() {
  local project_dir="$1"
  local task_number="$2"
  local current_state="$3"

  # Check for a network error before counting the failure against the task retry limit.
  local recent_output
  recent_output="$(_get_recent_failure_output "$project_dir")"
  if _is_network_error "$recent_output"; then
    _handle_network_retry "$project_dir" "$task_number" "$current_state"
    return
  fi

  # If the error was unrelated to the network, reset the network retry counter and clear the cooldown.
  reset_network_retries "$project_dir"
  clear_network_cooldown "$project_dir"

  local retry_count
  retry_count="$(get_retry_count "$project_dir")"
  local max_retries="${AUTOPILOT_MAX_RETRIES:-5}"

  if [[ "$retry_count" -ge "$max_retries" ]]; then
    _exhaust_retries "$project_dir" "$task_number" "$current_state"
    return
  fi

  # Save failure context for the next coder run before incrementing the retry count.
  _save_coder_retry_hints "$project_dir" "$task_number"

  # Still have retries — increment and go back to pending.
  increment_retry "$project_dir"
  reset_test_fix_retries "$project_dir"

  # From merging: go to fixed (not pending) to re-enter merge pipeline
  # without touching the branch — deleting the branch would close the PR.
  if [[ "$current_state" == "merging" ]]; then
    update_status "$project_dir" "fixed"
    return
  fi

  # From fixing/test_fixing: go to fixed (not pr_open) to enter the merge
  # handler directly — reviews already happened on the initial PR, so skip
  # re-review and only verify postfix tests before merging.
  if [[ "$current_state" == "fixing" || "$current_state" == "test_fixing" ]]; then
    update_status "$project_dir" "fixed"
    return
  fi

  # Set the state to pending to start a new coder run.
  update_status "$project_dir" "pending"
}

# Network errors do not count toward the regular retry limit. Pause when network retries run out.
# Retries 1-2 run on the next tick. Retry 3 and later retries set a 5-minute cooldown.
_handle_network_retry() {
  local project_dir="$1"
  local task_number="$2"
  local current_state="$3"
  local max_network="$AUTOPILOT_MAX_NETWORK_RETRIES"
  local cooldown_seconds="$AUTOPILOT_NETWORK_COOLDOWN_SECONDS"

  local net_count
  net_count="$(get_network_retries "$project_dir")"

  if [[ "$net_count" -ge "$max_network" ]]; then
    log_msg "$project_dir" "CRITICAL" \
      "Network retries exhausted (${net_count}/${max_network}) for task ${task_number} — pausing pipeline"
    echo "Network retries exhausted (${net_count}/${max_network}) for task ${task_number}" \
      > "${project_dir}/.autopilot/PAUSE"
    return
  fi

  increment_network_retries "$project_dir"
  local new_count
  new_count="$(get_network_retries "$project_dir")"

  # After 2 immediate retries, set a cooldown before the next attempt.
  if [[ "$new_count" -ge 3 ]]; then
    local now cooldown_until
    now="$(date +%s)"
    cooldown_until=$(( now + cooldown_seconds ))
    set_network_cooldown_until "$project_dir" "$cooldown_until"
    log_msg "$project_dir" "WARNING" \
      "Network error (retry ${new_count}/${max_network}) — cooldown ${cooldown_seconds}s (task ${task_number})"
  else
    log_msg "$project_dir" "WARNING" \
      "Network error (retry ${new_count}/${max_network}) — immediate retry (task ${task_number})"
  fi

  # Set the state to pending so the next tick retries the task.
  update_status "$project_dir" "pending"
}

# Diagnose the failure and skip the task when retries run out.
_exhaust_retries() {
  local project_dir="$1"
  local task_number="$2"
  local current_state="$3"
  local max_retries="${AUTOPILOT_MAX_RETRIES:-5}"

  log_msg "$project_dir" "ERROR" \
    "Max retries (${max_retries}) reached for task ${task_number}"

  # Run failure diagnosis.
  local task_body=""
  local tasks_file
  tasks_file="$(detect_tasks_file "$project_dir" 2>/dev/null)" || true
  if [[ -n "$tasks_file" ]]; then
    task_body="$(extract_task "$tasks_file" "$task_number")" || true
  fi

  run_diagnosis "$project_dir" "$task_number" \
    "$task_body" "$current_state" >/dev/null 2>&1 || {
    log_msg "$project_dir" "WARNING" \
      "Diagnosis failed for task ${task_number}"
  }

  # Try to clean up the worktree before skipping the failed task.
  cleanup_task_worktree "$project_dir" "$task_number" || \
    log_msg "$project_dir" "WARNING" \
      "Worktree cleanup failed for task ${task_number}"

  # Move to the next task after diagnosis.
  local next_task=$(( task_number + 1 ))
  write_state_num "$project_dir" "current_task" "$next_task"
  _reset_all_counters "$project_dir"
  _clear_task_state "$project_dir"

  # Always set the state to pending. If all tasks are done,
  # _handle_pending sets the state directly to completed.
  update_status "$project_dir" "pending"
}

# --- Coder Retry Hints ---

# Save failure context so the next coder can resume the previous attempt.
_save_coder_retry_hints() {
  local project_dir="$1"
  local task_number="$2"
  local hints_file="${project_dir}/.autopilot/logs/coder-retry-hints-task-${task_number}.md"

  mkdir -p "${project_dir}/.autopilot/logs"

  local hints=""

  # Include the last 20 lines of coder output if available.
  local coder_json="${project_dir}/.autopilot/logs/coder-task-${task_number}.json"
  if [[ -f "$coder_json" ]]; then
    local last_output
    last_output="$(tail -20 "$coder_json" 2>/dev/null)" || true
    if [[ -n "$last_output" ]]; then
      hints="${hints}### Last Coder Output (tail)
\`\`\`
${last_output}
\`\`\`

"
    fi
  fi

  # Include the git log of commits already on the branch.
  # Use the worktree path because the task branch is checked out there instead of in project_dir.
  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number" 2>/dev/null)" || {
    log_msg "$project_dir" "WARNING" \
      "Could not resolve task dir for task ${task_number} — falling back to project_dir"
    task_dir="$project_dir"
  }
  local branch_name=""
  branch_name="$(build_branch_name "$task_number" 2>/dev/null)" || true
  local target=""
  target="$(_resolve_checkout_target "$project_dir" 2>/dev/null)" || true
  local git_log=""
  if [[ -n "$branch_name" && -n "$target" ]]; then
    git_log="$(git -C "$task_dir" log "${target}..${branch_name}" \
      --oneline 2>/dev/null)" || true
  fi
  if [[ -n "$git_log" ]]; then
    hints="${hints}### Commits on Branch
\`\`\`
${git_log}
\`\`\`

"
  fi

  # Include recent error output if available.
  local recent_err
  recent_err="$(_get_recent_failure_output "$project_dir")" || true
  if [[ -n "$recent_err" ]]; then
    hints="${hints}### Error Output
\`\`\`
${recent_err}
\`\`\`
"
  fi

  if [[ -n "$hints" ]]; then
    echo "$hints" > "$hints_file"
    log_msg "$project_dir" "INFO" \
      "Saved retry hints for task ${task_number}: ${hints_file}"
  fi
}

# Read the task's coder retry hints file without deleting it.
_read_coder_retry_hints() {
  local project_dir="$1"
  local task_number="$2"
  local hints_file="${project_dir}/.autopilot/logs/coder-retry-hints-task-${task_number}.md"

  if [[ -s "$hints_file" ]]; then
    cat "$hints_file"
  fi
}

# Remove the coder retry hints file after a successful coder run.
_clean_coder_retry_hints() {
  local project_dir="$1"
  local task_number="$2"
  local hints_file="${project_dir}/.autopilot/logs/coder-retry-hints-task-${task_number}.md"

  if [[ -f "$hints_file" ]]; then
    rm -f "$hints_file"
    log_msg "$project_dir" "INFO" \
      "Cleaned up retry hints for task ${task_number}"
  fi
}

# --- PR Number Extraction ---

# Extract PR number from a GitHub PR URL.
_extract_pr_number() {
  local pr_url="$1"

  # Match /pull/NNN at end of URL.
  if [[ "$pr_url" =~ /pull/([0-9]+) ]]; then
    echo "${BASH_REMATCH[1]}"
    return 0
  fi

  # If the match fails, try the last numeric segment.
  local num
  num="$(grep -oE '[0-9]+$' <<< "$pr_url")"
  if [[ -n "$num" ]]; then
    echo "$num"
    return 0
  fi

  echo "0"
  return 1
}

# --- Clean Review Detection ---

# Clear the PR's reviewed status so the fixer runs.
_clear_reviewed_status() {
  local project_dir="$1"
  local pr_number="$2"
  local json_file="${project_dir}/.autopilot/reviewed.json"

  [[ -f "$json_file" ]] || return 0

  local pr_key="pr_${pr_number}"
  local updated
  updated="$(jq "del(.\"${pr_key}\")" "$json_file" 2>/dev/null)" || return 0
  echo "$updated" > "$json_file"
  log_msg "$project_dir" "INFO" \
    "Cleared reviewed status for PR #${pr_number}"
}

# --- Background Reviewer Trigger ---

# Spawn the reviewer in the background with a short delay.
_trigger_reviewer_background() {
  local project_dir="$1"
  local reviewer_account="${AUTOPILOT_REVIEWER_ACCOUNT:-}"
  local reviewer_bin
  reviewer_bin="${BASH_SOURCE[0]%/*}/../bin/autopilot-review"

  if [[ ! -x "$reviewer_bin" ]]; then
    log_msg "$project_dir" "WARNING" \
      "Reviewer binary not found at ${reviewer_bin} — skipping immediate trigger"
    return 0
  fi

  # Wait 3 seconds before starting the reviewer so GitHub has time to update
  # the PR metadata.
  (
    sleep 3
    "$reviewer_bin" "$project_dir" ${reviewer_account:+"$reviewer_account"}
  ) &
  local reviewer_pid=$!
  disown "$reviewer_pid" 2>/dev/null || true

  log_msg "$project_dir" "INFO" \
    "Triggered reviewer in background (PID=${reviewer_pid}, 3s delay)"
}

# --- Early Draft PR Creation ---

# Print the number of commits the current branch is ahead of the base branch.
# If git rev-list fails, return 1 so callers can distinguish
# "zero commits ahead" from "unable to count."
_count_commits_ahead() {
  local task_dir="$1"
  local base_branch
  base_branch="$(detect_default_branch "$task_dir")" || { echo "0"; return 0; }
  [[ -n "$base_branch" ]] || { echo "0"; return 0; }
  git -C "$task_dir" rev-list --count "${base_branch}..HEAD" 2>/dev/null || return 1
}

# Try to push the branch and create a draft PR before the coder starts.
# Store the PR number in state so the fixer can comment from the start.
# Try only once. Retries were removed to avoid blocking the tick.
_push_and_create_draft_pr() {
  local project_dir="$1"
  local task_number="$2"

  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number")"

  # Skip if branch has no commits ahead of base — GitHub rejects empty PRs.
  local commits_ahead
  if ! commits_ahead="$(_count_commits_ahead "$task_dir")"; then
    log_msg "$project_dir" "WARNING" \
      "Could not count commits ahead for task ${task_number} — proceeding with push"
    commits_ahead=""
  fi
  if [[ "$commits_ahead" == "0" ]]; then
    log_msg "$project_dir" "INFO" \
      "Skipping draft PR for task ${task_number} — no commits ahead of base"
    write_state "$project_dir" "pr_number" ""
    return 0
  fi

  # Try once to push the branch to the remote.
  if ! _push_branch_once "$project_dir" "$task_dir" "$task_number"; then
    write_state "$project_dir" "pr_number" ""
    return 0
  fi

  # Try once to create the draft PR.
  local pr_number
  pr_number="$(_create_draft_pr_once "$project_dir" "$task_number")"

  if [[ -n "$pr_number" && "$pr_number" != "0" ]]; then
    write_state "$project_dir" "pr_number" "$pr_number"
    write_state "$project_dir" "draft_pr_number" "$pr_number"
    log_msg "$project_dir" "INFO" \
      "Draft PR #${pr_number} created before coder for task ${task_number}"
    return 0
  fi

  # Creation failed — defensively clear pr_number.
  write_state "$project_dir" "pr_number" ""
  log_msg "$project_dir" "WARNING" \
    "Could not create draft PR before coder — will create after"
  return 0
}

# Push the branch once. Waiting between retries would block the tick.
_push_branch_once() {
  local project_dir="$1"
  local task_dir="$2"
  local task_number="$3"

  log_msg "$project_dir" "INFO" \
    "Pushing branch for task ${task_number}"
  if push_branch "$task_dir" 2>/dev/null; then
    return 0
  fi

  log_msg "$project_dir" "WARNING" \
    "Push failed for task ${task_number} — draft PR skipped"
  return 1
}

# Extract and validate the PR number from a URL. Echo the number on success.
_try_extract_pr_number() {
  local pr_url="$1"
  [[ -n "$pr_url" ]] || return 1

  local pr_number
  pr_number="$(_extract_pr_number "$pr_url")" || pr_number=""
  if [[ -n "$pr_number" && "$pr_number" != "0" ]]; then
    echo "$pr_number"
    return 0
  fi
  return 1
}

# Detect existing PR or create a new draft, returning the URL.
_detect_or_create_draft_pr() {
  local project_dir="$1"
  local task_number="$2"

  local pr_url=""
  pr_url="$(detect_task_pr "$project_dir" "$task_number" 2>/dev/null)" || true
  if [[ -n "$pr_url" ]]; then
    echo "$pr_url"
    return 0
  fi

  create_draft_pr "$project_dir" "$task_number" 2>/dev/null || true
}

# Try once to create a draft PR. Waiting between retries would block the tick.
_create_draft_pr_once() {
  local project_dir="$1"
  local task_number="$2"

  log_msg "$project_dir" "INFO" \
    "Creating draft PR for task ${task_number}"
  local pr_url
  pr_url="$(_detect_or_create_draft_pr "$project_dir" "$task_number")"

  local pr_number
  if pr_number="$(_try_extract_pr_number "$pr_url")"; then
    echo "$pr_number"
    return 0
  fi

  log_msg "$project_dir" "WARNING" \
    "Draft PR creation failed for task ${task_number} — will create after coder"
  echo ""
  return 0
}

# --- Pipeline Push/PR Creation ---

# Push the branch and create a PR — the pipeline's primary push/PR path.
_pipeline_push_and_create_pr() {
  local project_dir="$1"
  local task_number="$2"
  local last_err
  last_err="$(_last_error_file "$project_dir")"

  # Resolve the effective working directory (worktree path or project_dir).
  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number")"

  log_msg "$project_dir" "INFO" \
    "Pipeline pushing branch and creating PR for task ${task_number}"

  # Save stderr to last_error to detect network errors.
  if ! push_branch "$task_dir" 2>"$last_err"; then
    log_msg "$project_dir" "ERROR" \
      "Pipeline failed to push branch for task ${task_number}"
    return 1
  fi

  # Resolve task heading once — used for both title and body generation.
  local task_heading
  task_heading="$(resolve_task_title "$project_dir" "$task_number")" || true

  # Generate the PR title from the task heading. If the title is empty, use commit messages.
  local pr_title=""
  if [[ -n "$task_heading" ]]; then
    pr_title="$(_parse_title_from_heading "$task_heading")" || true
  fi
  if [[ -z "$pr_title" ]]; then
    pr_title="$(_extract_pr_title "" "$task_dir")" || \
      pr_title="Task ${task_number}"
  fi

  # Generate the PR body from Claude's summary of the diff.
  local pr_body
  # Read the diff from the worktree (task_dir). For the model footer, read
  # the coder JSON from the main project directory, where the coder saves it.
  pr_body="$(generate_pr_body "$task_dir" "$task_number" \
    "$task_heading" "$project_dir" 2>/dev/null)" || pr_body=""

  local pr_url
  pr_url="$(create_task_pr "$project_dir" "$task_number" \
    "$pr_title" "$pr_body" 2>"$last_err")" || {
    log_msg "$project_dir" "ERROR" \
      "Pipeline failed to create PR for task ${task_number}"
    return 1
  }

  echo "$pr_url"
}

# --- PR Merge Verification ---

# Verify that a PR was merged (not just closed) via gh CLI.
_verify_pr_merged() {
  local project_dir="$1"
  local pr_number="$2"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"

  local repo
  repo="$(get_repo_slug "$project_dir")" || {
    log_msg "$project_dir" "ERROR" \
      "Could not determine repo slug for merge verification of PR #${pr_number}"
    return 1
  }

  local pr_state
  pr_state="$(timeout "$timeout_gh" gh pr view "$pr_number" \
    --repo "$repo" --json state --jq '.state' 2>/dev/null)" || {
    log_msg "$project_dir" "ERROR" \
      "Failed to query PR #${pr_number} state via gh CLI"
    return 1
  }

  if [[ -z "$pr_state" ]]; then
    log_msg "$project_dir" "ERROR" \
      "Empty state response for PR #${pr_number} — cannot verify merge"
    return 1
  fi

  if [[ "$pr_state" == "MERGED" ]]; then
    return 0
  fi

  log_msg "$project_dir" "WARNING" \
    "PR #${pr_number} is not merged (state=${pr_state})"
  return 1
}

# --- Clean Review Detection ---

# Check reviewed.json to see whether all reviews for the PR were clean.
_all_reviews_clean_from_json() {
  local project_dir="$1"
  local pr_number="$2"
  local json_file="${project_dir}/.autopilot/reviewed.json"

  [[ -f "$json_file" ]] || return 1

  local pr_key="pr_${pr_number}"
  local json_content
  json_content="$(cat "$json_file" 2>/dev/null)" || return 1

  # Check that the PR key exists and has entries.
  local reviewer_count
  reviewer_count="$(jq -r ".\"${pr_key}\" | length // 0" \
    <<< "$json_content" 2>/dev/null)" || return 1
  [[ "$reviewer_count" -gt 0 ]] || return 1

  # Check that every reviewer's is_clean flag is true.
  local all_clean
  all_clean="$(jq -r "[.\"${pr_key}\" | to_entries[] | .value.is_clean] | all" \
    <<< "$json_content" 2>/dev/null)" || return 1
  [[ "$all_clean" == "true" ]]
}

# --- PR State Validation ---

# Validate that a PR is still usable. Handles merged detection and reopen.
# Returns 0 if PR is open (or no pr_number). Returns 1 if merged (caller
# should transition to merged). Returns 2 if closed and reopen failed.
_validate_pr_state() {
  local project_dir="$1"
  local pr_number="$2"

  # No PR to validate.
  if [[ -z "$pr_number" || "$pr_number" == "0" ]]; then
    return 0
  fi

  local pr_check=0
  _ensure_pr_open "$project_dir" "$pr_number" || pr_check=$?
  return "$pr_check"
}
