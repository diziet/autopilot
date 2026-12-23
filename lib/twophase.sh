#!/usr/bin/env bash
# Two-phase bats test runner for Autopilot.
# Phase 1: Run the test files that failed last time, so a known failure fails fast (~5s).
# Phase 2: Run full suite to catch regressions.
# Tracks failed test files between runs via .autopilot/.last-failed-tests.
# Can be sourced as a library or executed as a standalone script.

# When the shell sources this file, load it only once.
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  [[ -n "${_AUTOPILOT_TWOPHASE_LOADED:-}" ]] && return 0
  _AUTOPILOT_TWOPHASE_LOADED=1
fi

# Cache file path relative to project directory.
readonly _LAST_FAILED_FILE=".autopilot/.last-failed-tests"

# --- TAP Parsing ---

# Parse bats TAP output and print each path to a failed test file once.
parse_tap_failures() {
  local tap_output="$1"
  echo "$tap_output" | \
    grep -o 'in test file [^ ,)]*' | \
    sed 's/^in test file //' | \
    sort -u
}

# --- Cache Management ---

# Read paths to failed test files from stdin and write them to the cache file.
write_last_failed_tests() {
  local project_dir="$1"
  local cache_file="${project_dir}/${_LAST_FAILED_FILE}"
  mkdir -p "${cache_file%/*}"
  cat > "$cache_file"
}

# Read paths to failed test files from the cache, one path per line.
read_last_failed_tests() {
  local project_dir="$1"
  local cache_file="${project_dir}/${_LAST_FAILED_FILE}"
  [[ -f "$cache_file" ]] && cat "$cache_file"
}

# Remove the cache file for failed tests.
clear_last_failed_tests() {
  local project_dir="$1"
  rm -f "${project_dir}/${_LAST_FAILED_FILE}"
}

# Check whether the cache file for failed tests exists and is nonempty.
has_last_failed_tests() {
  local project_dir="$1"
  local cache_file="${project_dir}/${_LAST_FAILED_FILE}"
  [[ -f "$cache_file" ]] && [[ -s "$cache_file" ]]
}

# --- Two-Phase Runner ---

# Run bats on the test files that failed last time, then run the full suite if they pass.
# Print test output to stdout. Return 0 if the full suite passes or 1 if tests fail.
run_bats_two_phase() {
  local project_dir="${1:-.}"
  local test_dir="${2:-tests/}"

  # Load config if not already loaded (needed when run in a subprocess).
  if [[ -z "${_AUTOPILOT_CONFIG_LOADED:-}" ]]; then
    local _cfg
    _cfg="${BASH_SOURCE[0]%/*}/config.sh"
    if [[ -f "$_cfg" ]]; then
      # shellcheck source=lib/config.sh
      source "$_cfg"
      load_config "$project_dir"
    fi
  fi

  # Phase 1: Rerun tests that failed last time if the cache exists and is nonempty.
  if has_last_failed_tests "$project_dir"; then
    local phase1_result
    phase1_result="$(_run_phase1 "$project_dir")" || {
      echo "$phase1_result"
      return 1
    }
  fi

  # Phase 2: Full suite.
  _run_phase2 "$project_dir" "$test_dir"
}

# --- Internal Helpers ---

# Phase 1: Run only the test files that failed last time to detect repeat failures early.
_run_phase1() {
  local project_dir="$1"
  local failed_files=()

  while IFS= read -r filepath; do
    [[ -z "$filepath" ]] && continue
    if [[ -f "${project_dir}/${filepath}" ]]; then
      failed_files+=("$filepath")
    fi
  done < <(read_last_failed_tests "$project_dir")

  # Skip phase 1 if no valid test files remain.
  if [[ ${#failed_files[@]} -eq 0 ]]; then
    return 0
  fi

  local output exit_code=0
  output="$(cd "$project_dir" && bats --tap "${failed_files[@]}" 2>&1)" || exit_code=$?

  if [[ "$exit_code" -ne 0 ]]; then
    _update_failure_cache "$project_dir" "$output"
    echo "$output"
    return 1
  fi

  return 0
}

# Phase 2: Run the full test suite to catch regressions.
_run_phase2() {
  local project_dir="$1"
  local test_dir="${2:-tests/}"

  local jobs_arg=""
  if command -v parallel >/dev/null 2>&1; then
    jobs_arg="--jobs ${AUTOPILOT_TEST_JOBS:-20}"
  fi

  local output exit_code=0
  # shellcheck disable=SC2086
  output="$(cd "$project_dir" && bats --tap $jobs_arg "${test_dir}" 2>&1)" || exit_code=$?

  if [[ "$exit_code" -eq 0 ]]; then
    clear_last_failed_tests "$project_dir"
  else
    _update_failure_cache "$project_dir" "$output"
  fi

  echo "$output"
  return "$exit_code"
}

# Update the failure cache from TAP output.
_update_failure_cache() {
  local project_dir="$1"
  local tap_output="$2"

  local failures
  failures="$(parse_tap_failures "$tap_output")"
  if [[ -n "$failures" ]]; then
    echo "$failures" | write_last_failed_tests "$project_dir"
  fi
}

# --- Standalone Execution ---
# When executed directly (not sourced), run two-phase logic.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set -euo pipefail
  run_bats_two_phase "${1:-.}" "${2:-tests/}"
fi
