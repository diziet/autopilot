#!/usr/bin/env bash
# Test gate for Autopilot.
# Runs the project's test suite as a quality gate. Supports custom test
# commands, auto-detection of test frameworks, background execution in
# detached git worktrees, and Stop hook SHA flags to skip redundant runs.

# Guard against double-sourcing.
[[ -n "${_AUTOPILOT_TESTGATE_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_TESTGATE_LOADED=1

# shellcheck source=lib/config.sh
source "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/state.sh
source "${BASH_SOURCE[0]%/*}/state.sh"
# shellcheck source=lib/twophase.sh
source "${BASH_SOURCE[0]%/*}/twophase.sh"
# shellcheck source=lib/test-output.sh
source "${BASH_SOURCE[0]%/*}/test-output.sh"
# shellcheck source=lib/test-summary.sh
source "${BASH_SOURCE[0]%/*}/test-summary.sh"
# shellcheck source=lib/detect.sh
source "${BASH_SOURCE[0]%/*}/detect.sh"

# --- Exit Code Constants (exported for postfix.sh and merger.sh) ---
readonly TESTGATE_PASS=0
readonly TESTGATE_FAIL=1
readonly TESTGATE_SKIP=2
readonly TESTGATE_ALREADY_VERIFIED=3
readonly TESTGATE_ERROR=4
export TESTGATE_PASS TESTGATE_FAIL TESTGATE_SKIP
export TESTGATE_ALREADY_VERIFIED TESTGATE_ERROR

# --- Test Gate Artifact Management ---

# Clear stale test gate output and duration files before a new test run.
clear_test_gate_artifacts() {
  local project_dir="${1:-.}"
  rm -f "${project_dir}/.autopilot/test_gate_output.log"
  rm -f "${project_dir}/.autopilot/test_gate_duration"
}

# Write test output to the shared log file for PR comments and other consumers.
write_test_gate_output() {
  local project_dir="${1:-.}"
  local output="$2"
  mkdir -p "${project_dir}/.autopilot"
  echo "$output" > "${project_dir}/.autopilot/test_gate_output.log" 2>/dev/null || true
}

# Write the elapsed time in seconds to the duration file for PR comments and print the same value.
persist_test_gate_duration() {
  local project_dir="${1:-.}"
  local start_epoch="$2"
  local now_epoch elapsed
  now_epoch="$(date +%s)"
  elapsed=$(( now_epoch - start_epoch ))
  echo "$elapsed" > "${project_dir}/.autopilot/test_gate_duration" 2>/dev/null || true
  echo "$elapsed"
}

# --- SHA Flag Management ---

# Read the SHA that Stop hooks write when tests pass.
read_hook_sha_flag() {
  local project_dir="${1:-.}"
  local flag_file="${project_dir}/.autopilot/test_verified_sha"
  if [[ -f "$flag_file" ]]; then
    cat "$flag_file" 2>/dev/null
  fi
}

# Write the commit SHA to the flag file to record that tests passed.
write_hook_sha_flag() {
  local project_dir="${1:-.}"
  local sha="$2"
  mkdir -p "${project_dir}/.autopilot"
  echo "$sha" > "${project_dir}/.autopilot/test_verified_sha"
}

# Clear the SHA flag.
clear_hook_sha_flag() {
  rm -f "${1:-.}/.autopilot/test_verified_sha"
}

# Check whether HEAD matches the SHA in the flag file.
is_sha_verified() {
  local project_dir="${1:-.}"
  local current_sha verified_sha
  current_sha="$(git -C "$project_dir" rev-parse HEAD 2>/dev/null)" || return 1
  verified_sha="$(read_hook_sha_flag "$project_dir")"
  [[ -n "$verified_sha" ]] && [[ "$current_sha" = "$verified_sha" ]]
}

# --- Shared Validation ---

# Check the preconditions and resolve the test command. Print the command on success.
_resolve_test_cmd() {
  local project_dir="${1:-.}"
  is_sha_verified "$project_dir" && return "$TESTGATE_ALREADY_VERIFIED"
  local test_cmd
  test_cmd="$(detect_test_cmd "$project_dir")" || return "$TESTGATE_SKIP"
  local custom_cmd="${AUTOPILOT_TEST_CMD:-}"
  if [[ -z "$custom_cmd" ]] && ! _is_allowed_cmd "$test_cmd"; then
    return "$TESTGATE_ERROR"
  fi
  echo "$test_cmd"
}

# Log a message for a resolve exit code (non-zero).
_log_resolve_result() {
  local project_dir="$1"
  local code="$2"
  local context="${3:-}"
  case "$code" in
    "$TESTGATE_ALREADY_VERIFIED") log_msg "$project_dir" "INFO" "Tests already verified at current SHA — skipping${context}" ;;
    "$TESTGATE_SKIP") log_msg "$project_dir" "WARNING" "No test command detected — skipping${context}" ;;
    "$TESTGATE_ERROR") log_msg "$project_dir" "ERROR" "Auto-detected test command not on allowlist${context}" ;;
  esac
}

# --- Worktree Management ---

# Create a detached Git worktree to run tests in the background.
create_test_worktree() {
  local project_dir="${1:-.}"
  local branch="$2"
  local worktree_dir="${project_dir}/.autopilot/worktrees/test-$$"
  mkdir -p "${worktree_dir%/*}"
  if ! git -C "$project_dir" worktree add --detach "$worktree_dir" "$branch" >/dev/null 2>&1; then
    log_msg "$project_dir" "ERROR" "Failed to create test worktree for branch ${branch}"
    return 1
  fi
  log_msg "$project_dir" "INFO" "Created test worktree: ${worktree_dir}"
  echo "$worktree_dir"
}

# Remove the detached Git worktree after the tests finish.
remove_test_worktree() {
  local project_dir="${1:-.}"
  local worktree_dir="$2"
  [[ -z "$worktree_dir" ]] || [[ ! -d "$worktree_dir" ]] && return 0
  if git -C "$project_dir" worktree remove --force "$worktree_dir" 2>/dev/null; then
    log_msg "$project_dir" "INFO" "Removed test worktree: ${worktree_dir}"
  else
    log_msg "$project_dir" "WARNING" "Failed to remove worktree via git, falling back to rm"
    rm -rf "$worktree_dir"
    git -C "$project_dir" worktree prune 2>/dev/null || true
    log_msg "$project_dir" "INFO" "Cleaned up worktree: ${worktree_dir}"
  fi
}

# --- Venv Detection ---

# Build a shell command that activates the project venv if present, then runs the test command.
# If the worktree has no venv, look for one in orig_project_dir.
_build_test_shell_cmd() {
  local project_dir="$1"
  local test_cmd="$2"
  local orig_project_dir="${3:-$project_dir}"
  local activate=""
  if [[ -f "${project_dir}/.venv/bin/activate" ]]; then
    activate="${project_dir}/.venv/bin/activate"
  elif [[ -f "${project_dir}/venv/bin/activate" ]]; then
    activate="${project_dir}/venv/bin/activate"
  elif [[ -f "${orig_project_dir}/.venv/bin/activate" ]]; then
    activate="${orig_project_dir}/.venv/bin/activate"
  elif [[ -f "${orig_project_dir}/venv/bin/activate" ]]; then
    activate="${orig_project_dir}/venv/bin/activate"
  fi
  if [[ -n "$activate" ]]; then
    echo "source '${activate}' && ${test_cmd}"
  else
    echo "$test_cmd"
  fi
}

# --- Test Execution ---

# Run tests in the given directory with a timeout.
# Print test output to stdout and return TESTGATE_PASS or TESTGATE_FAIL.
# If fd 3 is open, write the raw exit code to it for diagnostic logging.
# Optional $4 specifies orig_project_dir for worktrees without a venv.
_run_test_cmd() {
  local work_dir="$1"
  local test_cmd="$2"
  local timeout_seconds="${3:-${AUTOPILOT_TIMEOUT_TEST_GATE:-300}}"
  local orig_project_dir="${4:-$work_dir}"
  local shell_cmd
  shell_cmd="$(_build_test_shell_cmd "$work_dir" "$test_cmd" "$orig_project_dir")"
  local raw_exit=0
  # Single quotes intentional: $1/$2 expand in inner bash, not outer.
  # shellcheck disable=SC2016
  timeout "$timeout_seconds" bash -c 'cd "$1" && eval "$2"' _ "$work_dir" "$shell_cmd" 2>&1 || raw_exit=$?
  # If fd 3 is open, write the raw exit code to it so callers can capture it for diagnostics.
  echo "$raw_exit" >&3 2>/dev/null || true
  [[ "$raw_exit" -eq 0 ]] && return "$TESTGATE_PASS"
  return "$TESTGATE_FAIL"
}

# --- Main Entry Points ---

# Run the test gate for a project. Returns a TESTGATE_* exit code.
# Uses two-phase runner for bats projects (fast rejection of known failures).
run_test_gate() {
  local project_dir="${1:-.}"

  # Clear the previous run's output log so PR comments show only the current run's results.
  clear_test_gate_artifacts "$project_dir"

  local test_cmd resolve_code=0
  test_cmd="$(_resolve_test_cmd "$project_dir")" || resolve_code=$?
  if [[ "$resolve_code" -ne 0 ]]; then
    _log_resolve_result "$project_dir" "$resolve_code"
    return "$resolve_code"
  fi

  local timeout_seconds="${AUTOPILOT_TIMEOUT_TEST_GATE:-300}"
  log_msg "$project_dir" "INFO" "Running test gate: ${test_cmd} (timeout=${timeout_seconds}s)"

  local start_epoch
  start_epoch="$(date +%s)"

  # Use the two-phase runner only when AUTOPILOT_TEST_CMD is empty or unset and detection selects bats.
  local gate_exit=0
  if [[ -z "${AUTOPILOT_TEST_CMD:-}" ]] && _is_bats_test_cmd "$test_cmd"; then
    _run_test_gate_bats "$project_dir" "$timeout_seconds" || gate_exit=$?
  else
    _run_test_gate_standard "$project_dir" "$test_cmd" "$timeout_seconds" || gate_exit=$?
  fi

  # Read test output from the log file written by _handle_test_gate_result.
  local output_log="${project_dir}/.autopilot/test_gate_output.log"
  local gate_output=""
  if [[ -f "$output_log" ]]; then
    gate_output="$(cat "$output_log" 2>/dev/null)" || true
  else
    log_msg "$project_dir" "WARNING" "test_gate_output.log not found — skipping summary"
  fi

  # Read raw exit code for timeout detection (gate_exit is remapped to 0/1).
  local raw_exit="$gate_exit"
  local raw_exit_file="${project_dir}/.autopilot/test_gate_raw_exit"
  [[ -f "$raw_exit_file" ]] && raw_exit="$(cat "$raw_exit_file" 2>/dev/null)" || true

  # Save the elapsed time for PR comments and pass it to the summary logger.
  local elapsed
  elapsed="$(persist_test_gate_duration "$project_dir" "$start_epoch")"

  # Log the TIMER and TEST_GATE summary lines. Use the raw exit code to detect timeouts.
  log_test_timing_and_summary "$project_dir" "test gate" \
    "$raw_exit" "$timeout_seconds" "$gate_output" "$elapsed" "$test_cmd"

  return "$gate_exit"
}

# Check whether the test command is bats or starts with bats followed by a space.
_is_bats_test_cmd() {
  local test_cmd="$1"
  [[ "$test_cmd" == "bats "* ]] || [[ "$test_cmd" == "bats" ]]
}

# Run the test gate with the two-phase bats runner.
_run_test_gate_bats() {
  local project_dir="$1"
  local timeout_seconds="$2"

  local output exit_code=0
  # Single quotes intentional: $1/$2 expand in inner bash, not outer.
  # shellcheck disable=SC2016
  output="$(timeout "$timeout_seconds" bash -c \
    'source "$1" && run_bats_two_phase "$2"' _ \
    "${BASH_SOURCE[0]%/*}/twophase.sh" "$project_dir" 2>&1)" || exit_code=$?

  _handle_test_gate_result "$project_dir" "$exit_code" "$output"
}

# Run the test gate in a single pass.
_run_test_gate_standard() {
  local project_dir="$1"
  local test_cmd="$2"
  local timeout_seconds="$3"

  local output raw_exit_file exit_code=0
  raw_exit_file="$(mktemp "${TMPDIR:-/tmp}/autopilot-raw-exit.XXXXXX")"
  output="$(_run_test_cmd "$project_dir" "$test_cmd" "$timeout_seconds" 3>"$raw_exit_file")" || exit_code=$?
  local raw_exit
  raw_exit="$(cat "$raw_exit_file" 2>/dev/null)"
  rm -f "$raw_exit_file"

  _handle_test_gate_result "$project_dir" "$exit_code" "$output" "${raw_exit:-unknown}"
}

# Extract failing test lines (TAP 'not ok') with assertion details from output.
# Echoes the extracted lines to stdout, empty if none found.
_extract_failing_tests() {
  local output="$1"
  echo "$output" | grep -A1 '^not ok' | grep -v '^--$' || true
}

# Log failing test names and assertion details prominently.
_log_failing_tests() {
  local project_dir="$1"
  local output="$2"
  local failures
  failures="$(_extract_failing_tests "$output")"
  if [[ -n "$failures" ]]; then
    log_msg "$project_dir" "ERROR" "Failing tests:"
    log_msg "$project_dir" "ERROR" "$failures"
  fi
}

# Log the test gate result and set the SHA flag if the tests pass.
# Write test output to test_gate_output.log for PR comments.
_handle_test_gate_result() {
  local project_dir="$1"
  local exit_code="$2"
  local output="$3"
  local raw_exit="${4:-${exit_code}}"

  # Write test output to the log file for PR comments and other consumers.
  local output_log="${project_dir}/.autopilot/test_gate_output.log"
  mkdir -p "${project_dir}/.autopilot"
  echo "$output" > "$output_log" 2>/dev/null || true

  # Save the raw exit code so the summary logger can detect timeouts.
  echo "$raw_exit" > "${project_dir}/.autopilot/test_gate_raw_exit" 2>/dev/null || true

  if [[ "$exit_code" -eq "$TESTGATE_PASS" ]]; then
    log_msg "$project_dir" "INFO" "Test gate PASSED"
    local current_sha
    current_sha="$(git -C "$project_dir" rev-parse HEAD 2>/dev/null)" || true
    [[ -n "$current_sha" ]] && write_hook_sha_flag "$project_dir" "$current_sha"
    return "$TESTGATE_PASS"
  fi

  log_msg "$project_dir" "ERROR" "Test gate FAILED (raw_exit=${raw_exit})"

  # Extract and log failing test names prominently before the tail.
  _log_failing_tests "$project_dir" "$output"

  local tail_lines="${AUTOPILOT_TEST_OUTPUT_TAIL:-80}"
  local trimmed_output
  trimmed_output="$(tail -n "$tail_lines" <<< "$output")"
  log_msg "$project_dir" "INFO" "Test output (last ${tail_lines} lines):"
  log_msg "$project_dir" "INFO" "$trimmed_output"
  return "$TESTGATE_FAIL"
}

# Run the test gate in the background in a detached worktree.
# Write the exit code to a result file that the caller polls.
run_test_gate_background() {
  local project_dir="${1:-.}"
  local branch="$2"
  local result_file="${project_dir}/.autopilot/test_gate_result"
  local output_log="${project_dir}/.autopilot/test_gate_output.log"

  local test_cmd resolve_code=0
  test_cmd="$(_resolve_test_cmd "$project_dir")" || resolve_code=$?
  if [[ "$resolve_code" -ne 0 ]]; then
    _log_resolve_result "$project_dir" "$resolve_code" " background gate"
    echo "$resolve_code" > "$result_file"
    echo "$result_file"
    return 0
  fi

  local timeout_seconds="${AUTOPILOT_TIMEOUT_TEST_GATE:-300}"
  log_msg "$project_dir" "INFO" "Starting background test gate: ${test_cmd} on ${branch}"

  local worktree_dir
  if ! worktree_dir="$(create_test_worktree "$project_dir" "$branch")"; then
    echo "$TESTGATE_ERROR" > "$result_file"
    echo "$result_file"
    return 0
  fi

  # Remove the previous result before starting the background process.
  rm -f "$result_file"

  local start_epoch
  start_epoch="$(date +%s)"

  (
    local bg_exit=0
    _run_test_cmd "$worktree_dir" "$test_cmd" "$timeout_seconds" "$project_dir" 3>/dev/null > "$output_log" 2>&1 || bg_exit=$?
    # The dispatcher polls for the result file to detect completion. Write the duration
    # and any SHA flag before creating the result file so all artifacts are available
    # when it appears. This prevents a TOCTOU race with _parse_test_summary_from_log.
    persist_test_gate_duration "$project_dir" "$start_epoch" >/dev/null
    if [[ "$bg_exit" -eq "$TESTGATE_PASS" ]]; then
      local sha
      sha="$(git -C "$worktree_dir" rev-parse HEAD 2>/dev/null)" || true
      [[ -n "$sha" ]] && write_hook_sha_flag "$project_dir" "$sha"
    fi
    # Write the result file last to signal completion.
    echo "$bg_exit" > "$result_file"
    remove_test_worktree "$project_dir" "$worktree_dir"
  ) &

  log_msg "$project_dir" "INFO" "Background test gate PID: $!"
  echo "$result_file"
}

# Check whether the result file exists to determine whether the background test gate has finished.
has_test_gate_result() {
  local project_dir="${1:-.}"
  local result_file="${project_dir}/.autopilot/test_gate_result"
  [[ -f "$result_file" ]]
}

# Read the background test gate result and return the stored exit code.
read_test_gate_result() {
  local project_dir="${1:-.}"
  local result_file="${project_dir}/.autopilot/test_gate_result"
  [[ ! -f "$result_file" ]] && return "$TESTGATE_ERROR"
  local result
  result="$(cat "$result_file" 2>/dev/null)"
  [[ -z "$result" ]] && return "$TESTGATE_ERROR"
  [[ "$result" =~ ^[0-9]+$ ]] || return "$TESTGATE_ERROR"
  return "$result"
}

# Clear the background test gate result file.
clear_test_gate_result() {
  local project_dir="${1:-.}"
  rm -f "${project_dir}/.autopilot/test_gate_result"
}
