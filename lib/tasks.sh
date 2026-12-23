#!/usr/bin/env bash
# Task file parsing for Autopilot.
# Supports both "## Task N" and "### PR N" heading formats.
# Auto-detects task file location and parses AUTOPILOT_CONTEXT_FILES.

# Prevent the shell from sourcing this file twice.
[[ -n "${_AUTOPILOT_TASKS_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_TASKS_LOADED=1

# Source config for AUTOPILOT_* variables.
# shellcheck source=lib/config.sh
source "${BASH_SOURCE[0]%/*}/config.sh"

# --- Task File Detection ---

# detect_tasks_file caches only successful lookups.
# A later lookup can find a file created after an earlier lookup failed.
_CACHED_TASKS_FILE=""
_CACHED_TASKS_FILE_DIR=""

# Reset the task caches during test setup so tests do not share cached values.
_reset_tasks_caches() {
  _CACHED_TASKS_FILE=""
  _CACHED_TASKS_FILE_DIR=""
}

# Find the tasks file in the project directory and cache successful lookups.
# Precedence: AUTOPILOT_TASKS_FILE config > tasks.md > *implementation*guide*.md
detect_tasks_file() {
  local project_dir="${1:-.}"

  # Return cached value if a successful lookup was cached for this directory.
  if [[ -n "$_CACHED_TASKS_FILE" && "$_CACHED_TASKS_FILE_DIR" == "$project_dir" ]]; then
    echo "$_CACHED_TASKS_FILE"
    return 0
  fi

  # An explicit AUTOPILOT_TASKS_FILE wins. If that file is missing, return 1
  # without trying the fallbacks.
  if [[ -n "${AUTOPILOT_TASKS_FILE:-}" ]]; then
    local explicit="${project_dir}/${AUTOPILOT_TASKS_FILE}"
    if [[ -f "$explicit" ]]; then
      _CACHED_TASKS_FILE="$explicit"
      _CACHED_TASKS_FILE_DIR="$project_dir"
      echo "$explicit"
      return 0
    fi
    return 1
  fi

  # Try tasks.md first
  if [[ -f "${project_dir}/tasks.md" ]]; then
    _CACHED_TASKS_FILE="${project_dir}/tasks.md"
    _CACHED_TASKS_FILE_DIR="$project_dir"
    echo "${project_dir}/tasks.md"
    return 0
  fi

  # Try *implementation*guide*.md with either Implementation or implementation and either Guide or guide.
  local matches=()
  local match
  for match in "${project_dir}"/*[Ii]mplementation*[Gg]uide*.md; do
    if [[ -f "$match" ]]; then
      matches+=("$match")
    fi
  done

  if [[ ${#matches[@]} -eq 0 ]]; then
    return 1
  fi

  # Warn if multiple files match the glob fallback.
  # Uses echo >&2 rather than log_msg because this runs before pipeline init
  # (log_msg requires .autopilot/logs to exist).
  if [[ ${#matches[@]} -gt 1 ]]; then
    local file_list
    printf -v file_list '%s, ' "${matches[@]}"
    file_list="${file_list%, }"
    echo "WARNING: Multiple task files found: ${file_list}. Using: ${matches[0]}. Set AUTOPILOT_TASKS_FILE to be explicit." >&2
  fi

  _CACHED_TASKS_FILE="${matches[0]}"
  _CACHED_TASKS_FILE_DIR="$project_dir"
  echo "${matches[0]}"
  return 0
}

# --- Task Parsing ---

# Count the tasks in the tasks file.
count_tasks() {
  local tasks_file="$1"

  [[ -f "$tasks_file" ]] || return 1

  local format
  format="$(_detect_task_format "$tasks_file")"

  case "$format" in
    task_n) grep -c '^## Task [0-9]' "$tasks_file" ;;
    pr_n)   grep -c '^### PR [0-9]' "$tasks_file" ;;
    *)      echo "0"; return 1 ;;
  esac
}

# Extract the task body for the given task number.
extract_task() {
  local tasks_file="$1"
  local task_number="$2"

  [[ -f "$tasks_file" ]] || return 1
  [[ "$task_number" =~ ^[0-9]+$ ]] || return 1

  local format
  format="$(_detect_task_format "$tasks_file")"

  case "$format" in
    task_n) _extract_task_body "$tasks_file" "$task_number" "## Task" ;;
    pr_n)   _extract_task_body "$tasks_file" "$task_number" "### PR" ;;
    *)      return 1 ;;
  esac
}

# Detect whether the file uses "## Task N" or "### PR N" format.
_detect_task_format() {
  local tasks_file="$1"

  if grep -q '^## Task [0-9]' "$tasks_file" 2>/dev/null; then
    echo "task_n"
  elif grep -q '^### PR [0-9]' "$tasks_file" 2>/dev/null; then
    echo "pr_n"
  else
    echo "unknown"
  fi
}

# Extract the task body between heading N and heading N+1. Stop at EOF if there is no next heading.
_extract_task_body() {
  local tasks_file="$1"
  local task_number="$2"
  local heading_prefix="$3"

  local in_task=0
  local found=0
  local output=""

  while IFS= read -r line; do
    # Check whether the line matches the requested task heading.
    if [[ "$line" =~ ^${heading_prefix}[[:space:]]+${task_number}([^0-9]|$) ]]; then
      in_task=1
      found=1
      output="${line}"
      continue
    fi

    # Once the task starts, stop at the next task heading.
    if [[ "$in_task" -eq 1 ]]; then
      if [[ "$line" =~ ^${heading_prefix}[[:space:]]+[0-9] ]]; then
        break
      fi
      output="${output}
${line}"
    fi
  done < "$tasks_file"

  if [[ "$found" -eq 1 ]]; then
    echo "$output"
    return 0
  fi
  return 1
}

# Extract the first heading line as the title for the given task number.
extract_task_title() {
  local tasks_file="$1"
  local task_number="$2"

  [[ -f "$tasks_file" ]] || return 1

  local format
  format="$(_detect_task_format "$tasks_file")"

  local pattern
  case "$format" in
    task_n) pattern="^## Task ${task_number}([^0-9]|$)" ;;
    pr_n)   pattern="^### PR ${task_number}([^0-9]|$)" ;;
    *)      return 1 ;;
  esac

  local match
  match="$(grep -E "$pattern" "$tasks_file" | head -1)"
  if [[ -z "$match" ]]; then
    return 1
  fi
  echo "$match"
}

# --- Context Files ---

# Split AUTOPILOT_CONTEXT_FILES at colons and print one path per line.
# Resolve relative paths from project_dir. Skip missing files.
parse_context_files() {
  local project_dir="${1:-.}"
  local context_files="${AUTOPILOT_CONTEXT_FILES:-}"

  [[ -z "$context_files" ]] && return 0

  local IFS=':'
  local path
  for path in $context_files; do
    # Skip empty segments, including those caused by leading or trailing colons.
    [[ -z "$path" ]] && continue

    local resolved
    # Use absolute paths unchanged. Resolve relative paths from project_dir.
    if [[ "$path" = /* ]]; then
      resolved="$path"
    else
      resolved="${project_dir}/${path}"
    fi

    if [[ -f "$resolved" ]]; then
      echo "$resolved"
    fi
  done
}

# Read all context files and concatenate their contents.
read_context_files() {
  local project_dir="${1:-.}"
  local file_list
  local output=""

  file_list="$(parse_context_files "$project_dir")"
  [[ -z "$file_list" ]] && return 0

  while IFS= read -r file_path; do
    [[ -z "$file_path" ]] && continue
    if [[ -n "$output" ]]; then
      output="${output}

---

"
    fi
    output="${output}$(<"$file_path")"
  done <<< "$file_list"

  echo "$output"
}
