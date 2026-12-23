#!/usr/bin/env bash
# State management for Autopilot.
# Pipeline initialization, atomic state reads and writes, logging with rotation,
# status transitions, counters for retries and test fixes, and locks.

# Skip this file if the shell has already sourced it.
[[ -n "${_AUTOPILOT_STATE_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_STATE_LOADED=1

# Source config for AUTOPILOT_* variables.
# shellcheck source=lib/config.sh
source "${BASH_SOURCE[0]%/*}/config.sh"

# Valid state transitions (from→to).
readonly _VALID_TRANSITIONS="
pending:implementing
pending:completed
implementing:test_fixing
implementing:pr_open
implementing:merged
implementing:pending
test_fixing:pr_open
test_fixing:fixed
test_fixing:pending
pr_open:reviewed
pr_open:test_fixing
pr_open:merged
pr_open:pending
reviewed:fixing
reviewed:fixed
reviewed:merged
reviewed:pending
reviewed:pr_open
fixing:fixed
fixing:reviewed
fixing:pr_open
fixing:pending
fixed:merging
fixed:reviewed
fixed:pr_open
fixed:test_fixing
fixed:pending
merging:merging
merging:merged
merging:reviewed
merging:fixed
merging:pending
merged:pending
merged:completed
completed:pending
"

# --- Initialization ---

# Create the .autopilot/ directory tree and initial state.json.
init_pipeline() {
  local project_dir="${1:-.}"
  local state_dir="${project_dir}/.autopilot"

  mkdir -p "${state_dir}/logs" "${state_dir}/locks"

  if [[ ! -f "${state_dir}/state.json" ]]; then
    _write_state_file "${state_dir}/state.json" \
      '{"status":"pending","current_task":1,"retry_count":0,"test_fix_retries":0}'
  fi
}

# --- State Read/Write (Atomic) ---

# Field names must start with a letter or underscore and contain only letters, digits, or underscores.
_validate_field_name() {
  local field="$1"
  if [[ ! "$field" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
    return 1
  fi
}

# Read a field from state.json using jq.
read_state() {
  local project_dir="${1:-.}"
  local field="$2"
  local state_file="${project_dir}/.autopilot/state.json"

  if ! _validate_field_name "$field"; then
    log_msg "$project_dir" "ERROR" "Invalid field name: ${field}"
    return 1
  fi

  if [[ ! -f "$state_file" ]]; then
    echo ""
    return 1
  fi

  jq -r ".${field} // empty" "$state_file" 2>/dev/null
}

# Read multiple fields from state.json in a single jq call.
# Outputs one value per line. A missing field prints an empty line, unlike
# read_state, which prints nothing. Callers that use { read -r a; read -r b; }
# therefore get exactly one line per field.
read_state_multi() {
  local project_dir="${1:-.}"
  shift
  local state_file="${project_dir}/.autopilot/state.json"

  if [[ ! -f "$state_file" ]]; then
    local field
    for field in "$@"; do
      echo ""
    done
    return 1
  fi

  # Build a jq expression that outputs each field on its own line.
  local jq_expr=""
  local field
  for field in "$@"; do
    if ! _validate_field_name "$field"; then
      log_msg "$project_dir" "ERROR" "Invalid field name: ${field}"
      return 1
    fi
    jq_expr="${jq_expr}(.${field} // \"\"), "
  done
  # Remove the trailing comma and space.
  jq_expr="${jq_expr%, }"

  jq -r "$jq_expr" "$state_file" 2>/dev/null
}

# Apply an arbitrary jq transformation to state.json atomically.
_jq_transform_state() {
  local project_dir="$1"; shift
  local state_file="${project_dir}/.autopilot/state.json"
  local tmp_file="${state_file}.tmp.$$"
  if jq "$@" "$state_file" > "$tmp_file" 2>/dev/null; then
    mv -f "$tmp_file" "$state_file"
  else
    rm -f "$tmp_file"
    return 1
  fi
}

# Atomically write a field to state.json using the given jq arg type.
_write_state_field() {
  local project_dir="${1:-.}"
  local jq_flag="$2"
  local field="$3"
  local value="$4"

  if ! _validate_field_name "$field"; then
    log_msg "$project_dir" "ERROR" "Invalid field name: ${field}"
    return 1
  fi

  if [[ ! -f "${project_dir}/.autopilot/state.json" ]]; then
    log_msg "$project_dir" "ERROR" "state.json not found — run init_pipeline first"
    return 1
  fi

  if ! _jq_transform_state "$project_dir" "$jq_flag" v "$value" ".${field} = \$v"; then
    log_msg "$project_dir" "ERROR" "Failed to write state field: ${field}"
    return 1
  fi
}

# Write a string field to state.json atomically using a temporary file and mv.
write_state() { _write_state_field "${1:-.}" "--arg" "$2" "$3"; }

# Write a numeric field to state.json atomically.
write_state_num() { _write_state_field "${1:-.}" "--argjson" "$2" "$3"; }

# Atomically write raw JSON content to a state file.
_write_state_file() {
  local target_file="$1"
  local content="$2"
  local tmp_file="${target_file}.tmp.$$"

  echo "$content" > "$tmp_file"
  mv -f "$tmp_file" "$target_file"
}

# --- Logging ---

# The module-level caches for log_msg are an exception to the "all variables
# must be local" rule. They persist across calls so log_msg need not run date
# or wc -l for every message. The _ prefix marks the caches as internal.
# They last until the shell exits.
_LOG_CACHED_TS=""   # Cached date timestamp string.
_LOG_LAST_SEC=""    # SECONDS value when timestamp was last computed.
_LOG_MSG_COUNT=0    # Number of messages since the last log rotation check.

# Number of messages between log rotation checks.
readonly _LOG_ROTATE_INTERVAL=1000

# Write the timestamp, level, and message to pipeline.log. Rotate the log if needed.
log_msg() {
  local project_dir="${1:-.}"
  local level="$2"
  local message="$3"
  local log_dir="${project_dir}/.autopilot/logs"
  local log_file="${log_dir}/pipeline.log"

  # Skip mkdir when the directory already exists.
  [[ -d "$log_dir" ]] || mkdir -p "$log_dir"

  # Reuse the cached timestamp. Run date only when $SECONDS changes.
  if [[ "$_LOG_LAST_SEC" != "$SECONDS" ]]; then
    _LOG_CACHED_TS="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    _LOG_LAST_SEC="$SECONDS"
  fi
  local timestamp="${_LOG_CACHED_TS:=$(date -u '+%Y-%m-%dT%H:%M:%SZ')}"
  echo "${timestamp} [${level}] ${message}" >> "$log_file"

  # Check for rotation every _LOG_ROTATE_INTERVAL messages. AUTOPILOT_MAX_LOG_LINES
  # is a soft limit because the log can reach MAX_LOG_LINES + _LOG_ROTATE_INTERVAL - 1
  # lines before rotation.
  _LOG_MSG_COUNT=$(( _LOG_MSG_COUNT + 1 ))
  if (( _LOG_MSG_COUNT >= _LOG_ROTATE_INTERVAL )); then
    _LOG_MSG_COUNT=0
    _rotate_log "$log_file"
  fi
}

# Rotate the log when it exceeds AUTOPILOT_MAX_LOG_LINES lines.
# Keep the newest AUTOPILOT_MAX_LOG_LINES / 2 lines.
# log_msg checks only every _LOG_ROTATE_INTERVAL messages, so the log can
# exceed MAX_LOG_LINES by up to _LOG_ROTATE_INTERVAL - 1 lines.
_rotate_log() {
  local log_file="$1"
  local max_lines="${AUTOPILOT_MAX_LOG_LINES:-50000}"

  [[ ! -f "$log_file" ]] && return 0

  local line_count
  line_count="$(wc -l < "$log_file" | tr -d ' ')"

  if [[ "$line_count" -gt "$max_lines" ]]; then
    local keep_lines=$(( max_lines / 2 ))
    local tmp_file="${log_file}.rotate.$$"
    tail -n "$keep_lines" "$log_file" > "$tmp_file"
    mv -f "$tmp_file" "$log_file"
  fi
}

# --- Status Transitions ---

# Update pipeline status with transition validation.
update_status() {
  local project_dir="${1:-.}"
  local new_status="$2"

  local current_status
  current_status="$(read_state "$project_dir" "status")"

  if ! _is_valid_transition "$current_status" "$new_status"; then
    log_msg "$project_dir" "ERROR" \
      "Invalid transition: ${current_status} -> ${new_status}"
    return 1
  fi

  if ! write_state "$project_dir" "status" "$new_status"; then
    log_msg "$project_dir" "ERROR" "Failed to write status: ${new_status}"
    return 1
  fi
  log_msg "$project_dir" "INFO" "Status: ${current_status} -> ${new_status}"
}

# Check if a state transition is valid.
_is_valid_transition() {
  local from="$1"
  local to="$2"
  local pair="${from}:${to}"

  echo "$_VALID_TRANSITIONS" | grep -qFx "${pair}"
}

# --- Generic Counter Helpers ---

# Read a counter from state.json. Print 0 if the value is empty.
_get_counter() {
  local project_dir="$1"
  local field="$2"
  local value

  value="$(read_state "$project_dir" "$field")"
  if [[ -z "$value" ]]; then
    echo "0"
  else
    echo "$value"
  fi
}

# Increment a counter in state.json by 1.
_increment_counter() {
  local project_dir="$1"
  local field="$2"
  local current

  current="$(_get_counter "$project_dir" "$field")"
  local new_value=$(( current + 1 ))
  write_state_num "$project_dir" "$field" "$new_value"
}

# Reset a counter in state.json to 0.
_reset_counter() {
  local project_dir="$1"
  local field="$2"

  write_state_num "$project_dir" "$field" 0
}

# --- Increment-and-Log Helper ---

# Increment the counter and log its new value and maximum in a warning.
_increment_and_log_counter() {
  local project_dir="${1:-.}"
  local field="$2"
  local label="$3"
  local max_val="$4"
  _increment_counter "$project_dir" "$field"
  local new_val
  new_val="$(_get_counter "$project_dir" "$field")"
  log_msg "$project_dir" "WARNING" "${label} incremented to ${new_val}/${max_val}"
}

# --- Retry Tracking (Public API) ---

# Get the current retry count for the active task.
get_retry_count() { _get_counter "${1:-.}" "retry_count"; }

# Increment the retry count for the active task.
increment_retry() {
  _increment_and_log_counter "${1:-.}" "retry_count" \
    "Retry" "${AUTOPILOT_MAX_RETRIES}"
}

# Reset the retry count, for example when the pipeline advances to the next task.
reset_retry() { _reset_counter "${1:-.}" "retry_count"; }

# --- Test Fix Retry Tracking (Public API) ---

# Get the current test fix retry count.
get_test_fix_retries() { _get_counter "${1:-.}" "test_fix_retries"; }

# Increment the test fix retry count.
increment_test_fix_retries() {
  _increment_and_log_counter "${1:-.}" "test_fix_retries" \
    "Test fix retry" "${AUTOPILOT_MAX_TEST_FIX_RETRIES}"
}

# Reset the test fix retry count.
reset_test_fix_retries() { _reset_counter "${1:-.}" "test_fix_retries"; }

# --- Reviewer Retry Tracking (Public API) ---

# Get the number of consecutive reviewer failures.
get_reviewer_retries() { _get_counter "${1:-.}" "reviewer_retry_count"; }

# Increment the reviewer retry count on consecutive failures.
increment_reviewer_retries() {
  _increment_and_log_counter "${1:-.}" "reviewer_retry_count" \
    "Reviewer retry" "${AUTOPILOT_MAX_REVIEWER_RETRIES:-5}"
}

# Reset the reviewer retry count, for example when a review succeeds.
reset_reviewer_retries() { _reset_counter "${1:-.}" "reviewer_retry_count"; }

# --- Reviewer Cooldown (Public API) ---

# Get the reviewer cooldown expiration time in epoch seconds. Return 0 if no time is set.
get_reviewer_cooldown_until() {
  local val
  val="$(_get_counter "${1:-.}" "reviewer_cooldown_until")"
  echo "${val:-0}"
}

# Set the reviewer cooldown expiration time in epoch seconds.
set_reviewer_cooldown_until() {
  local project_dir="${1:-.}"
  local until_epoch="$2"
  write_state_num "$project_dir" "reviewer_cooldown_until" "$until_epoch"
}

# Clear the reviewer cooldown by setting its expiration time to 0.
clear_reviewer_cooldown() {
  write_state_num "${1:-.}" "reviewer_cooldown_until" 0
}

# Check whether the reviewer cooldown is active.
is_in_reviewer_cooldown() {
  local project_dir="${1:-.}"
  local cooldown_until
  cooldown_until="$(get_reviewer_cooldown_until "$project_dir")"
  [[ "$cooldown_until" -gt 0 ]] || return 1
  local now
  now="$(date +%s)"
  [[ "$now" -lt "$cooldown_until" ]]
}

# --- Fixer Retry Tracking (Public API) ---

# Get the number of retries after fixer crashes.
get_fixer_retries() { _get_counter "${1:-.}" "fixer_retry_count"; }

# Increment the fixer retry count when the fixer crashes consecutively.
increment_fixer_retries() {
  _increment_and_log_counter "${1:-.}" "fixer_retry_count" \
    "Fixer retry" "${AUTOPILOT_MAX_FIXER_RETRIES:-1}"
}

# Reset the fixer retry count, for example when a fix succeeds or the task advances.
reset_fixer_retries() { _reset_counter "${1:-.}" "fixer_retry_count"; }

# --- Network Retry Tracking (Public API) ---

# Get the current network retry count.
get_network_retries() { _get_counter "${1:-.}" "network_retry_count"; }

# Increment the network retry count on consecutive network failures.
increment_network_retries() {
  _increment_and_log_counter "${1:-.}" "network_retry_count" \
    "Network retry" "${AUTOPILOT_MAX_NETWORK_RETRIES:-20}"
}

# Reset the network retry count, for example when an operation succeeds.
reset_network_retries() { _reset_counter "${1:-.}" "network_retry_count"; }

# --- Network Cooldown (Public API) ---

# Get the network cooldown expiration time in epoch seconds. Return 0 if no time is set.
get_network_cooldown_until() {
  local val
  val="$(_get_counter "${1:-.}" "network_cooldown_until")"
  echo "${val:-0}"
}

# Set the network cooldown expiration time in epoch seconds.
set_network_cooldown_until() {
  local project_dir="${1:-.}"
  local until_epoch="$2"
  write_state_num "$project_dir" "network_cooldown_until" "$until_epoch"
}

# Clear the network cooldown by setting its expiration time to 0.
clear_network_cooldown() {
  write_state_num "${1:-.}" "network_cooldown_until" 0
}

# Check whether the network cooldown is active.
is_in_network_cooldown() {
  local project_dir="${1:-.}"
  local cooldown_until
  cooldown_until="$(get_network_cooldown_until "$project_dir")"
  [[ "$cooldown_until" -gt 0 ]] || return 1
  local now
  now="$(date +%s)"
  [[ "$now" -lt "$cooldown_until" ]]
}

# --- Merge Retry Tracking (Public API) ---

# Get the current merge retry count.
get_merge_retries() { _get_counter "${1:-.}" "merge_retry_count"; }

# Increment the merge retry count when merges fail consecutively.
increment_merge_retries() {
  _increment_and_log_counter "${1:-.}" "merge_retry_count" \
    "Merge retry" "${AUTOPILOT_MAX_MERGE_RETRIES:-3}"
}

# Reset the merge retry count, for example when a merge succeeds or the task advances.
reset_merge_retries() { _reset_counter "${1:-.}" "merge_retry_count"; }

# --- Diff Reduction Retry Tracking (Public API) ---

# Get the current diff reduction retry count.
get_diff_reduction_retries() { _get_counter "${1:-.}" "diff_reduction_retry_count"; }

# Increment the diff reduction retry count.
increment_diff_reduction_retries() {
  _increment_and_log_counter "${1:-.}" "diff_reduction_retry_count" \
    "Diff reduction retry" "${AUTOPILOT_MAX_DIFF_REDUCTION_RETRIES:-2}"
}

# Reset the diff reduction retry count.
reset_diff_reduction_retries() { _reset_counter "${1:-.}" "diff_reduction_retry_count"; }

# --- Lock Management ---

# Acquire a named lock atomically and write the PID to the lock file. Return 1 if the lock is held.
acquire_lock() {
  local project_dir="${1:-.}"
  local lock_name="${2:-pipeline}"
  local lock_dir="${project_dir}/.autopilot/locks"
  local lock_file="${lock_dir}/${lock_name}.lock"

  mkdir -p "$lock_dir"

  # Use noclobber to create the lock file atomically and prevent a TOCTOU race between processes.
  if (set -C; echo "$$" > "$lock_file") 2>/dev/null; then
    return 0
  fi

  # Check whether the existing lock is stale.
  local existing_pid
  existing_pid="$(cat "$lock_file" 2>/dev/null)"

  if _is_lock_stale "$project_dir" "$lock_file" "$existing_pid"; then
    log_msg "$project_dir" "WARNING" \
      "Removing stale lock ${lock_name} (pid=${existing_pid})"
    rm -f "$lock_file"
    # Retry atomic creation (another process may have grabbed it)
    if (set -C; echo "$$" > "$lock_file") 2>/dev/null; then
      return 0
    fi
  fi

  return 1
}

# Release a named lock. Only releases if we own it (PID matches).
release_lock() {
  local project_dir="${1:-.}"
  local lock_name="${2:-pipeline}"
  local lock_file="${project_dir}/.autopilot/locks/${lock_name}.lock"

  if [[ ! -f "$lock_file" ]]; then
    return 0
  fi

  local lock_pid
  lock_pid="$(cat "$lock_file" 2>/dev/null)"

  if [[ "$lock_pid" = "$$" ]]; then
    rm -f "$lock_file"
  else
    log_msg "$project_dir" "WARNING" \
      "Cannot release lock ${lock_name}: owned by pid ${lock_pid}, we are $$"
    return 1
  fi
}

# Check if a lock is stale (dead PID or age exceeds threshold).
_is_lock_stale() {
  local project_dir="$1"
  local lock_file="$2"
  local lock_pid="$3"
  local stale_minutes
  # Use explicit override if set, otherwise derive from agent timeouts
  if [[ -n "${AUTOPILOT_STALE_LOCK_MINUTES:-}" ]]; then
    stale_minutes="$AUTOPILOT_STALE_LOCK_MINUTES"
  else
    stale_minutes="$(_compute_stale_lock_minutes)"
  fi

  # Empty PID means lock is corrupt/stale — treat as stale
  [[ -z "$lock_pid" ]] && return 0

  # Check if PID is dead (ps -p works without signal permission, unlike kill -0)
  if ! ps -p "$lock_pid" >/dev/null 2>&1; then
    return 0
  fi

  # Check whether the lock file's age exceeds the stale threshold.
  if _is_lock_file_old "$lock_file" "$stale_minutes"; then
    return 0
  fi

  # The process is still running and the lock file's age has not exceeded the threshold.
  return 1
}

# Check if a lock file is older than the given threshold in minutes.
_is_lock_file_old() {
  local lock_file="$1"
  local stale_minutes="$2"

  [[ ! -f "$lock_file" ]] && return 1

  local now file_mtime age_seconds stale_seconds
  now="$(date +%s)"
  stale_seconds=$(( stale_minutes * 60 ))

  # macOS and GNU stat have different syntax
  if stat -f '%m' "$lock_file" >/dev/null 2>&1; then
    # macOS/BSD stat
    file_mtime="$(stat -f '%m' "$lock_file")"
  else
    # GNU stat
    file_mtime="$(stat -c '%Y' "$lock_file")"
  fi

  age_seconds=$(( now - file_mtime ))
  [[ "$age_seconds" -ge "$stale_seconds" ]]
}
