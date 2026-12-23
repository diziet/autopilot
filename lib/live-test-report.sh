#!/usr/bin/env bash
# Live test validation and report generation for Autopilot.
# Checks pipeline outputs and produces a pass/fail report.

# Skip this file if the shell has already sourced it.
[[ -n "${_AUTOPILOT_LIVE_TEST_REPORT_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_LIVE_TEST_REPORT_LOADED=1

# Validate live test results and generate a report.
# Return 0 if all tests pass, 1 if any fail, 2 on timeout, or 3 if setup fails.
validate_live_test() {
  local run_dir="$1"
  local repo_dir="$2"
  local exit_code="$3"

  local metrics_file="${repo_dir}/.autopilot/metrics.csv"
  local timing_file="${repo_dir}/.autopilot/phase_timing.csv"
  local usage_file="${repo_dir}/.autopilot/token_usage.csv"
  local tasks_file="${repo_dir}/tasks.md"

  local total_tasks merged_count failed_tasks
  total_tasks="$(_count_report_tasks "$tasks_file")"
  merged_count="$(_count_merged "$metrics_file")"
  failed_tasks="$(_find_failed_tasks "$metrics_file" "$total_tasks")"

  local total_cost duration_str start_time end_time
  total_cost="$(_sum_csv_column "$usage_file" 7)"
  start_time="$(_read_file_or_default "${run_dir}/start_time" "0")"
  end_time="$(date +%s)"
  duration_str="$(_format_duration "$start_time" "$end_time")"

  # Determine the final result from the exit code and task status.
  local result_code result_label
  result_code="$(_determine_result "$exit_code" "$merged_count" "$total_tasks")"
  result_label="$(_result_label "$result_code" "$merged_count" "$total_tasks")"

  _write_report "$run_dir" "$repo_dir" "$duration_str" "$total_cost" \
    "$result_label" "$total_tasks" "$failed_tasks"

  _write_summary "${run_dir}/summary.txt" "$result_label" "$merged_count" \
    "$total_tasks" "$duration_str" "$total_cost"

  return "$result_code"
}

# Count tasks in tasks.md.
_count_report_tasks() {
  local tasks_file="$1"
  [[ -f "$tasks_file" ]] || { echo 0; return 0; }
  local count
  count="$(grep -c '^## Task [0-9]' "$tasks_file" 2>/dev/null)" || true
  echo "${count:-0}"
}

# Skip the header and count rows marked merged in metrics.csv.
_count_merged() {
  local metrics_file="$1"
  [[ -f "$metrics_file" ]] || { echo 0; return 0; }
  local count
  count="$(awk -F, 'NR > 1 && $2 == "merged"' "$metrics_file" | wc -l | tr -d ' ')"
  echo "$count"
}

# Find task numbers that are not merged.
_find_failed_tasks() {
  local metrics_file="$1"
  local total_tasks="$2"

  [[ -f "$metrics_file" ]] || { echo ""; return 0; }

  local failed=""
  local task_num
  for task_num in $(seq 1 "$total_tasks"); do
    if ! awk -F, -v t="$task_num" 'NR > 1 && $1 == t && $2 == "merged"' \
        "$metrics_file" | grep -q .; then
      failed="${failed:+${failed},}${task_num}"
    fi
  done
  echo "$failed"
}

# Sum a numeric column from a CSV file, optionally filtered by task number.
# Usage: _sum_csv_column file column [task_num]
_sum_csv_column() {
  local file="$1"
  local column="$2"
  local task_num="${3:-}"

  [[ -f "$file" ]] || { echo "0.0000"; return 0; }

  if [[ -n "$task_num" ]]; then
    awk -F, -v t="$task_num" -v c="$column" \
      'NR > 1 && $1 == t {sum += $c} END {printf "%.4f", sum}' "$file"
  else
    awk -F, -v c="$column" \
      'NR > 1 {sum += $c} END {printf "%.4f", sum}' "$file"
  fi
}

# Read the file's contents. If the file is missing, return the default.
_read_file_or_default() {
  local filepath="$1"
  local default="$2"
  if [[ -f "$filepath" ]]; then
    cat "$filepath"
  else
    echo "$default"
  fi
}

# Format the time between two timestamps in epoch seconds as "Xm Ys".
_format_duration() {
  local start="$1"
  local end="$2"

  # Print "unknown" if the timing data is missing or invalid.
  if [[ "$start" -le 0 ]] || [[ "$end" -lt "$start" ]]; then
    echo "unknown"
    return 0
  fi

  local elapsed=$(( end - start ))
  local minutes=$(( elapsed / 60 ))
  local seconds=$(( elapsed % 60 ))
  echo "${minutes}m ${seconds}s"
}

# Determine the exit code for the live test result.
_determine_result() {
  local loop_exit="$1"
  local merged="$2"
  local total="$3"

  # Print the loop's exit code unchanged if setup failed or the loop timed out.
  if [[ "$loop_exit" -eq 2 ]]; then
    echo 2
    return 0
  fi
  if [[ "$loop_exit" -eq 3 ]]; then
    echo 3
    return 0
  fi

  # Check if all tasks merged.
  if [[ "$merged" -ge "$total" ]] && [[ "$total" -gt 0 ]]; then
    echo 0
  else
    echo 1
  fi
}

# Human-readable result label.
_result_label() {
  local code="$1"
  local merged="$2"
  local total="$3"

  case "$code" in
    0) echo "PASS (${merged}/${total} tasks completed)" ;;
    1) echo "FAIL (${merged}/${total} tasks completed)" ;;
    2) echo "TIMEOUT (${merged}/${total} tasks completed)" ;;
    3) echo "SETUP FAILED" ;;
    *) echo "UNKNOWN (exit code ${code})" ;;
  esac
}

# Build a Markdown table row for one task.
_task_row() {
  local task_num="$1"
  local metrics_file="$2"
  local timing_file="$3"
  local usage_file="$4"

  local state pr duration cost
  state="$(_task_field "$metrics_file" "$task_num" 2)"
  pr="$(_task_field "$metrics_file" "$task_num" 3)"
  duration="$(_task_duration "$timing_file" "$task_num")"
  cost="$(_sum_csv_column "$usage_file" 7 "$task_num")"

  echo "| ${task_num} | ${state:-unknown} | ${duration:-—} | \$${cost:-0.0000} | ${pr:+#}${pr:-—} |"
}

# Skip the header and extract the task's field from metrics.csv.
_task_field() {
  local file="$1"
  local task_num="$2"
  local field="$3"
  [[ -f "$file" ]] || return 0
  awk -F, -v t="$task_num" -v f="$field" \
    'NR > 1 && $1 == t {print $f}' "$file" | head -1
}

# Calculate the task's total duration from phase_timing.csv.
_task_duration() {
  local file="$1"
  local task_num="$2"
  [[ -f "$file" ]] || return 0
  local total_ms
  total_ms="$(awk -F, -v t="$task_num" \
    'NR > 1 && $1 == t {sum += $4} END {print sum+0}' "$file")"
  if [[ "$total_ms" -gt 0 ]]; then
    local secs=$(( total_ms / 1000 ))
    local minutes=$(( secs / 60 ))
    local seconds=$(( secs % 60 ))
    echo "${minutes}m ${seconds}s"
  fi
}

# Write the full Markdown report using file paths derived from run_dir and repo_dir.
_write_report() {
  local run_dir="$1"
  local repo_dir="$2"
  local duration="$3"
  local total_cost="$4"
  local result_label="$5"
  local total_tasks="$6"
  local failed_tasks="$7"

  local report_file="${run_dir}/report.md"
  local metrics_file="${repo_dir}/.autopilot/metrics.csv"
  local timing_file="${repo_dir}/.autopilot/phase_timing.csv"
  local usage_file="${repo_dir}/.autopilot/token_usage.csv"

  local report_date
  report_date="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  {
    echo "# Autopilot Live Test Report"
    echo ""
    echo "**Date:** ${report_date}"
    echo "**Duration:** ${duration}"
    echo "**Total cost:** \$${total_cost}"
    echo "**Result:** ${result_label}"
    echo ""
    echo "| Task | State | Duration | Cost | PR |"
    echo "|------|-------|----------|------|----|"

    local task_num
    for task_num in $(seq 1 "$total_tasks"); do
      _task_row "$task_num" "$metrics_file" "$timing_file" "$usage_file"
    done

    echo ""
    echo "## Failures"
    if [[ -z "$failed_tasks" ]]; then
      echo "None."
    else
      _write_failure_details "$failed_tasks" "$metrics_file"
    fi
  } > "$report_file"
}

# Write failure details for each failed task.
_write_failure_details() {
  local failed_csv="$1"
  local metrics_file="$2"

  local task_num
  IFS=',' read -ra failed_arr <<< "$failed_csv"
  for task_num in "${failed_arr[@]}"; do
    local state
    state="$(_task_field "$metrics_file" "$task_num" 2)"
    echo "- Task ${task_num}: ${state:-no metrics entry}"
  done
}

# Write a short summary for the status command.
_write_summary() {
  local summary_file="$1"
  local result_label="$2"
  local merged="$3"
  local total="$4"
  local duration="$5"
  local cost="$6"

  {
    echo "Result: ${result_label}"
    echo "Tasks: ${merged}/${total} merged"
    echo "Duration: ${duration}"
    echo "Cost: \$${cost}"
  } > "$summary_file"
}
