#!/usr/bin/env bash
# Post-fix verification for Autopilot.
# Runs the test gate after the fixer finishes and spawns a fix-tests agent if
# the tests fail. Also checks that the fixer pushed, by comparing the remote
# branch SHA before and after. If a gh api call fails, that check is skipped.

# Skip this file if the shell has already sourced it.
[[ -n "${_AUTOPILOT_POSTFIX_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_POSTFIX_LOADED=1

# Source dependencies.
# shellcheck source=lib/config.sh
source "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/state.sh
source "${BASH_SOURCE[0]%/*}/state.sh"
# shellcheck source=lib/claude.sh
source "${BASH_SOURCE[0]%/*}/claude.sh"
# shellcheck source=lib/testgate.sh
source "${BASH_SOURCE[0]%/*}/testgate.sh"
# shellcheck source=lib/hooks.sh
source "${BASH_SOURCE[0]%/*}/hooks.sh"
# shellcheck source=lib/git-ops.sh
source "${BASH_SOURCE[0]%/*}/git-ops.sh"
# shellcheck source=lib/gh.sh
source "${BASH_SOURCE[0]%/*}/gh.sh"
# shellcheck source=lib/test-summary.sh
source "${BASH_SOURCE[0]%/*}/test-summary.sh"
# shellcheck source=lib/metrics.sh
source "${BASH_SOURCE[0]%/*}/metrics.sh"

# Resolve paths relative to this script when the shell sources it.
_POSTFIX_LIB_DIR="${BASH_SOURCE[0]%/*}"
_POSTFIX_PROMPTS_DIR="${_POSTFIX_LIB_DIR}/../prompts"
_POSTFIX_TWOPHASE_PATH="${_POSTFIX_LIB_DIR}/twophase.sh"

# --- Exit Code Constants (exported for dispatcher and other modules) ---
readonly POSTFIX_PASS=0
readonly POSTFIX_FAIL=1
readonly POSTFIX_ERROR=2
export POSTFIX_PASS POSTFIX_FAIL POSTFIX_ERROR

# --- Push Verification ---

# Fetch the branch's remote HEAD SHA. If the fetch fails, print nothing and return 0.
fetch_remote_sha() {
  local project_dir="${1:-.}"
  local branch_name="$2"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"

  local repo
  repo="$(get_repo_slug "$project_dir")" || {
    log_msg "$project_dir" "WARNING" "Could not determine repo slug for SHA fetch"
    return 0
  }

  local sha
  sha="$(_run_with_stderr_capture "$project_dir" --level WARNING timeout "$timeout_gh" gh api \
    "repos/${repo}/git/ref/heads/${branch_name}" \
    --jq '.object.sha')" || {
    log_msg "$project_dir" "WARNING" \
      "gh api failed fetching SHA for ${branch_name} — degrading gracefully"
    return 0
  }

  echo "$sha"
}

# Compare the remote SHAs before and after the fixer runs to verify that it pushed new commits.
verify_fixer_push() {
  local project_dir="${1:-.}"
  local branch_name="$2"
  local sha_before="$3"

  # Without a before-SHA there is nothing to compare, so treat the push as done.
  if [[ -z "$sha_before" ]]; then
    log_msg "$project_dir" "WARNING" \
      "No pre-fixer SHA available — skipping push verification"
    return 0
  fi

  local sha_after
  sha_after="$(fetch_remote_sha "$project_dir" "$branch_name")"

  # If the after-SHA cannot be fetched, skip the check and return 0.
  if [[ -z "$sha_after" ]]; then
    log_msg "$project_dir" "WARNING" \
      "Could not fetch post-fixer SHA — skipping push verification"
    return 0
  fi

  if [[ "$sha_before" = "$sha_after" ]]; then
    log_msg "$project_dir" "WARNING" \
      "Fixer did not push: SHA unchanged (${sha_before})"
    return 1
  fi

  log_msg "$project_dir" "INFO" \
    "Fixer push verified: ${sha_before} -> ${sha_after}"
  return 0
}

# --- Fix-Tests Agent ---

# Build the prompt for the fix-tests agent.
build_fix_tests_prompt() {
  local task_number="$1"
  local pr_number="$2"
  local test_output="$3"
  local branch_name="$4"

  local trimmed_output
  trimmed_output="$(truncate_test_output "$test_output")"
  local truncation_note="" original_lines
  if original_lines="$(_parse_truncation_sentinel "$trimmed_output")"; then
    truncation_note=" (truncated from ${original_lines} lines)"
    trimmed_output="$(_strip_truncation_sentinel "$trimmed_output")"
  fi

  cat <<EOF
## Task ${task_number} — Failing Tests on PR #${pr_number}

**Branch:** \`${branch_name}\`

${_TEST_FAILURE_INSTRUCTION}

### Test Output${truncation_note}

\`\`\`
${trimmed_output}
\`\`\`

### Instructions

1. Read the test output and understand what is failing.
2. Read the relevant test files and source code.
3. Fix the root cause — do not weaken assertions.
4. Commit with \`fix:\` prefix after each fix.
5. Run the full test suite after each fix.
6. Push your commits.
EOF
}

# Start a fix-tests agent to fix failing tests.
run_fix_tests() {
  local project_dir="${1:-.}"
  local task_number="$2"
  local pr_number="$3"
  local test_output="$4"

  local timeout_fix_tests="${AUTOPILOT_TIMEOUT_FIX_TESTS:-600}"
  local config_dir="${AUTOPILOT_CODER_CONFIG_DIR:-}"
  local branch_name
  branch_name="$(build_branch_name "$task_number")"

  # Use the worktree path or project_dir as the working directory.
  local work_dir
  work_dir="$(resolve_task_dir "$project_dir" "$task_number")"

  # Include the test output in the user prompt.
  local user_prompt
  user_prompt="$(build_fix_tests_prompt "$task_number" \
    "$pr_number" "$test_output" "$branch_name")"

  # Read the system prompt from fix-tests.md.
  local system_prompt
  system_prompt="$(_read_prompt_file "${_POSTFIX_PROMPTS_DIR}/fix-tests.md" \
    "$project_dir")" || {
    log_msg "$project_dir" "ERROR" "Failed to read fix-tests prompt"
    return 1
  }

  # Delegate to shared agent lifecycle helper.
  _AGENT_EXTRA_CONTEXT="PR #${pr_number}" \
    _AGENT_WORK_DIR="$work_dir" \
    _run_agent_with_hooks "$project_dir" "$config_dir" "FixTests" \
    "$task_number" "$timeout_fix_tests" "$user_prompt" \
    "--system-prompt" "$system_prompt"
}

# --- Post-Fix Verification ---

# After the fixer finishes, verify that it pushed new commits and run the tests.
# If the tests fail, start a fix-tests agent.
run_postfix_verification() {
  local project_dir="${1:-.}"
  local task_number="$2"
  local pr_number="$3"
  local sha_before="${4:-}"

  local branch_name
  branch_name="$(build_branch_name "$task_number")"

  # Use the worktree path or project_dir as the working directory.
  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number")"

  # Step 1: Verify that the fixer pushed new commits.
  if ! verify_fixer_push "$project_dir" "$branch_name" "$sha_before"; then
    log_msg "$project_dir" "WARNING" \
      "Fixer did not push for task ${task_number} — proceeding with tests anyway"
  fi

  # Step 2: Pull the latest changes before running the tests.
  _pull_latest "$task_dir" "$branch_name"

  # In worktree mode (task_dir != project_dir), the background test gate wrote
  # its output and duration to project_dir. Clear both so the PR comment does
  # not show data from that earlier run.
  if [[ "$task_dir" != "$project_dir" ]]; then
    clear_test_gate_artifacts "$project_dir"
  fi

  # Step 3: Run the test gate.
  local test_exit=0
  local test_output
  test_output="$(_run_postfix_tests "$task_dir")" || test_exit=$?

  # Accumulate test duration for phase summary.
  record_test_gate_metrics "$project_dir" "$task_dir" "$task_number" "$test_exit"

  if [[ "$test_exit" -eq "$TESTGATE_PASS" ]] || \
     [[ "$test_exit" -eq "$TESTGATE_SKIP" ]] || \
     [[ "$test_exit" -eq "$TESTGATE_ALREADY_VERIFIED" ]]; then
    log_msg "$project_dir" "INFO" \
      "Post-fix tests passed for task ${task_number}"
    return "$POSTFIX_PASS"
  fi

  # Test gate internal error (e.g., command not on allowlist).
  if [[ "$test_exit" -eq "$TESTGATE_ERROR" ]]; then
    log_msg "$project_dir" "ERROR" \
      "Test gate error for task ${task_number} — cannot run tests"
    return "$POSTFIX_ERROR"
  fi

  # Save test output for the fixer and test fixer prompts.
  save_task_test_output_raw "$project_dir" "$task_number" "$test_output"

  # Step 4: Tests failed — check test fix retry budget.
  local retries
  retries="$(get_test_fix_retries "$project_dir")"
  local max_retries="${AUTOPILOT_MAX_TEST_FIX_RETRIES:-3}"

  if [[ "$retries" -ge "$max_retries" ]]; then
    log_msg "$project_dir" "ERROR" \
      "Test fix retries exhausted (${retries}/${max_retries}) for task ${task_number}"
    return "$POSTFIX_FAIL"
  fi

  # Step 5: Start the fix-tests agent.
  increment_test_fix_retries "$project_dir"
  log_msg "$project_dir" "INFO" \
    "Spawning fix-tests agent (attempt $((retries + 1))/${max_retries})"

  local fix_exit=0 _fix_output
  _fix_output="$(run_fix_tests "$project_dir" "$task_number" "$pr_number" \
    "$test_output")" || fix_exit=$?

  if [[ "$fix_exit" -ne 0 ]]; then
    log_msg "$project_dir" "WARNING" \
      "Fix-tests agent exited with code ${fix_exit} for task ${task_number}"
  fi

  # Step 6: Run the tests again after the fix-tests agent finishes.
  _pull_latest "$task_dir" "$branch_name"
  local retest_exit=0
  _run_postfix_tests "$task_dir" >/dev/null 2>&1 || retest_exit=$?

  # Accumulate test duration for phase summary.
  record_test_gate_metrics "$project_dir" "$task_dir" "$task_number" "$retest_exit"

  if [[ "$retest_exit" -eq "$TESTGATE_PASS" ]] || \
     [[ "$retest_exit" -eq "$TESTGATE_SKIP" ]] || \
     [[ "$retest_exit" -eq "$TESTGATE_ALREADY_VERIFIED" ]]; then
    log_msg "$project_dir" "INFO" \
      "Tests passed after fix-tests agent for task ${task_number}"
    return "$POSTFIX_PASS"
  fi

  log_msg "$project_dir" "WARNING" \
    "Tests still failing after fix-tests agent for task ${task_number}"
  return "$POSTFIX_FAIL"
}

# --- Internal Helpers ---


# Fetch the branch and hard-reset the checkout to origin/<branch>, discarding local changes.
_pull_latest() {
  local project_dir="$1"
  local branch_name="$2"

  git -C "$project_dir" fetch origin "$branch_name" 2>/dev/null || {
    log_msg "$project_dir" "WARNING" "Failed to fetch branch ${branch_name}"
    return 0
  }

  git -C "$project_dir" checkout "$branch_name" 2>/dev/null || true
  git -C "$project_dir" reset --hard "origin/${branch_name}" 2>/dev/null || {
    log_msg "$project_dir" "WARNING" "Failed to reset to origin/${branch_name}"
    return 0
  }
}

# Run the tests, capture and print their output, and return the testgate exit code.
_run_postfix_tests() {
  local project_dir="${1:-.}"

  # Clear the previous output log so PR comments show only the current run.
  clear_test_gate_artifacts "$project_dir"

  # Clear any stale SHA verification flag before running the tests.
  clear_hook_sha_flag "$project_dir"

  # Resolve the test command (checks SHA flag, detects framework, validates).
  local test_cmd resolve_code=0
  test_cmd="$(_resolve_test_cmd "$project_dir")" || resolve_code=$?
  if [[ "$resolve_code" -ne 0 ]]; then
    _log_resolve_result "$project_dir" "$resolve_code" " (postfix)"
    return "$resolve_code"
  fi

  local timeout_seconds="${AUTOPILOT_TIMEOUT_TEST_GATE:-300}"
  log_msg "$project_dir" "INFO" "Running postfix tests: ${test_cmd} (timeout=${timeout_seconds}s)"

  local start_epoch
  start_epoch="$(date +%s)"

  # Use the two-phase runner only when bats is detected automatically and AUTOPILOT_TEST_CMD is empty or unset.
  local output exit_code=0
  if [[ -z "${AUTOPILOT_TEST_CMD:-}" ]] && _is_bats_test_cmd "$test_cmd"; then
    local twophase_script="${_POSTFIX_TWOPHASE_PATH:-${BASH_SOURCE[0]%/*}/twophase.sh}"
    if [[ ! -f "$twophase_script" ]]; then
      log_msg "$project_dir" "ERROR" "twophase.sh not found at ${twophase_script}"
      return "$TESTGATE_ERROR"
    fi
    # Single quotes intentional: $1/$2 expand in inner bash, not outer.
    # shellcheck disable=SC2016
    output="$(timeout "$timeout_seconds" bash -c \
      'source "$1" && run_bats_two_phase "$2"' _ \
      "$twophase_script" "$project_dir" 2>&1)" || exit_code=$?
    # Preserve raw exit for timeout detection before remapping.
    local raw_exit="$exit_code"
    # Map the raw bats exit code to a testgate code. Log timeouts (124) separately.
    if [[ "$exit_code" -eq 124 ]]; then
      log_msg "$project_dir" "WARNING" \
        "Postfix bats tests timed out after ${timeout_seconds}s"
      exit_code="$TESTGATE_FAIL"
    elif [[ "$exit_code" -ne 0 ]]; then
      exit_code="$TESTGATE_FAIL"
    fi
  else
    output="$(_run_test_cmd "$project_dir" "$test_cmd" "$timeout_seconds" 3>/dev/null)" || exit_code=$?
    local raw_exit="$exit_code"
  fi

  # Save the elapsed time and write the output log for PR comments.
  local elapsed
  elapsed="$(persist_test_gate_duration "$project_dir" "$start_epoch")"
  write_test_gate_output "$project_dir" "$output"

  # Log the TIMER and TEST_GATE summary. Use raw_exit to detect timeouts.
  log_test_timing_and_summary "$project_dir" "post-fix tests" \
    "$raw_exit" "$timeout_seconds" "$output" "$elapsed" "$test_cmd"

  if [[ "$exit_code" -eq "$TESTGATE_PASS" ]]; then
    log_msg "$project_dir" "INFO" "Postfix tests PASSED"
    local current_sha
    current_sha="$(git -C "$project_dir" rev-parse HEAD 2>/dev/null)" || true
    [[ -n "$current_sha" ]] && write_hook_sha_flag "$project_dir" "$current_sha"
  else
    log_msg "$project_dir" "ERROR" "Postfix tests FAILED"
  fi

  # Echo test output so callers can capture it for the fix-tests agent.
  echo "$output"
  return "$exit_code"
}
