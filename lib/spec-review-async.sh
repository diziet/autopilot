#!/usr/bin/env bash
# Background execution for the spec compliance review.
# Runs run_spec_review in the background and tracks it with a PID file.
# Sourced by lib/spec-review.sh, whose functions and constants it uses.

# Prevent the script from being sourced twice.
[[ -n "${_AUTOPILOT_SPEC_REVIEW_ASYNC_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_SPEC_REVIEW_ASYNC_LOADED=1

# Maximum number of stderr log files to keep across runs.
readonly _SPEC_REVIEW_STDERR_KEEP=5

# --- PID File Paths ---

# The PID file for background spec review contains "PID TASK_NUMBER".
_spec_review_pid_file() {
  local project_dir="${1:-.}"
  echo "${project_dir}/.autopilot/spec-review.pid"
}

# Path to the exit code file for background spec review.
_spec_review_exit_file() {
  local project_dir="${1:-.}"
  echo "${project_dir}/.autopilot/spec-review.exit"
}

# Path to the stderr capture log for background spec review.
_spec_review_stderr_path() {
  local project_dir="${1:-.}"
  local task_number="${2:-}"
  if [[ -n "$task_number" ]]; then
    echo "${project_dir}/.autopilot/logs/spec-review-stderr-task-${task_number}.log"
  else
    echo "${project_dir}/.autopilot/logs/spec-review-stderr.log"
  fi
}

# --- Async Launcher ---

# Start the spec review in the background and write its PID to the PID file.
run_spec_review_async() {
  local project_dir="${1:-.}"
  local task_number="$2"

  # Validate task number.
  if [[ ! "$task_number" =~ ^[0-9]+$ ]]; then
    log_msg "$project_dir" "ERROR" \
      "Invalid task number for async spec review: ${task_number}"
    return "$SPEC_REVIEW_ERROR"
  fi

  local pid_file
  pid_file="$(_spec_review_pid_file "$project_dir")"
  local exit_file
  exit_file="$(_spec_review_exit_file "$project_dir")"

  # Skip if a review is already running.
  if [[ -f "$pid_file" ]]; then
    local existing_content existing_pid
    existing_content="$(cat "$pid_file" 2>/dev/null)" || true
    existing_pid="${existing_content%% *}"
    if [[ -n "$existing_pid" && "$existing_pid" =~ ^[0-9]+$ ]] \
        && kill -0 "$existing_pid" 2>/dev/null; then
      log_msg "$project_dir" "INFO" \
        "Spec review already running (PID=${existing_pid}) — skipping"
      return 0
    fi
  fi

  # Remove the exit file left by the previous run.
  rm -f "$exit_file"

  # Log stderr from the background subshell so errors are not lost.
  local stderr_log
  stderr_log="$(_spec_review_stderr_path "$project_dir" "$task_number")"
  mkdir -p "${project_dir}/.autopilot/logs"

  # Run run_spec_review in a background subshell. With set +e, the subshell
  # records the exit code even if the review fails. The log file captures
  # stderr for diagnosis.
  (
    set +e
    run_spec_review "$project_dir" "$task_number"
    echo "$?" > "$exit_file"
  ) 2>"$stderr_log" &
  local bg_pid=$!

  # Write PID and task number to tracking file (format: "PID TASK_NUMBER").
  echo "${bg_pid} ${task_number}" > "$pid_file"

  log_msg "$project_dir" "INFO" \
    "Spec review spawned in background for task ${task_number} (PID=${bg_pid})"
  return 0
}

# --- Completion Check ---

# Return 0 if the background spec review has finished or no review is running.
# Return 1 if the review is still running.
check_spec_review_completion() {
  local project_dir="${1:-.}"
  local pid_file
  pid_file="$(_spec_review_pid_file "$project_dir")"

  # No PID file means no async review was started.
  if [[ ! -f "$pid_file" ]]; then
    return 0
  fi

  local pid_content
  pid_content="$(cat "$pid_file" 2>/dev/null)" || {
    rm -f "$pid_file"
    return 0
  }

  # Parse the PID and optional task number from "PID [TASK_NUMBER]".
  local bg_pid task_number=""
  bg_pid="${pid_content%% *}"
  if [[ "$pid_content" == *" "* ]]; then
    task_number="${pid_content#* }"
  fi

  # Remove the PID file if the PID is empty or non-numeric.
  if [[ -z "$bg_pid" || ! "$bg_pid" =~ ^[0-9]+$ ]]; then
    rm -f "$pid_file"
    return 0
  fi

  # The stderr log path includes the task number. Reject non-numeric task numbers
  # so the PID file cannot specify a path outside the logs directory.
  if [[ -n "$task_number" && ! "$task_number" =~ ^[0-9]+$ ]]; then
    log_msg "$project_dir" "WARNING" \
      "Invalid task number in PID file: ${task_number} — falling back to generic stderr log"
    task_number=""
  fi

  # Check if the process is still running.
  if kill -0 "$bg_pid" 2>/dev/null; then
    log_msg "$project_dir" "DEBUG" \
      "Spec review still running (PID=${bg_pid})"
    return 1
  fi

  # The process has finished. Read the exit code and clean up.
  local exit_file
  exit_file="$(_spec_review_exit_file "$project_dir")"
  local exit_code="0"
  if [[ -f "$exit_file" ]]; then
    exit_code="$(cat "$exit_file" 2>/dev/null)" || exit_code="0"
  fi

  log_msg "$project_dir" "INFO" \
    "Background spec review completed (PID=${bg_pid}, exit=${exit_code})"

  # Log captured stderr for diagnosis (WARNING on failure, DEBUG on success).
  local stderr_log
  stderr_log="$(_spec_review_stderr_path "$project_dir" "$task_number")"
  if [[ -f "$stderr_log" && -s "$stderr_log" ]]; then
    local level="DEBUG" label="Spec review background stderr (success)"
    if [[ "$exit_code" != "0" ]]; then
      level="WARNING"
      label="Spec review background stderr"
    fi
    _log_file_tail "$project_dir" "$level" "$label" "$stderr_log"
  fi

  # Remove the legacy fallback stderr log whose name has no task number.
  rm -f "$(_spec_review_stderr_path "$project_dir")"

  # Keep the _SPEC_REVIEW_STDERR_KEEP newest stderr logs and remove the rest.
  _cleanup_old_stderr_logs "$project_dir"

  rm -f "$pid_file" "$exit_file"
  return 0
}

# --- Stderr Log Cleanup ---

# Keep the _SPEC_REVIEW_STDERR_KEEP newest spec-review stderr logs and remove the rest.
_cleanup_old_stderr_logs() {
  local project_dir="${1:-.}"
  local logs_dir="${project_dir}/.autopilot/logs"
  [[ -d "$logs_dir" ]] || return 0

  local -a files=()
  local f
  for f in "$logs_dir"/spec-review-stderr-task-*.log; do
    [[ -f "$f" ]] || continue
    files+=("$f")
  done

  local count="${#files[@]}"
  [[ "$count" -le "$_SPEC_REVIEW_STDERR_KEEP" ]] && return 0

  # Sort logs by modification time, newest first, and remove logs beyond the limit.
  local -a sorted=()
  while IFS= read -r f; do
    sorted+=("$f")
  done < <(ls -1t "${files[@]}" 2>/dev/null)

  local sorted_count="${#sorted[@]}"
  local i
  for (( i = _SPEC_REVIEW_STDERR_KEEP; i < sorted_count; i++ )); do
    rm -f "${sorted[$i]}"
  done
}
