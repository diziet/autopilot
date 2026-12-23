#!/usr/bin/env bash
# Preflight checks for Autopilot.
# Validates dependencies, git repo state, GitHub auth, tasks file,
# CLAUDE.md, and non-interactive mode permission flags before pipeline starts.

# Skip initialization if this file has already been sourced.
[[ -n "${_AUTOPILOT_PREFLIGHT_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_PREFLIGHT_LOADED=1

# Source config for AUTOPILOT_* variables.
# shellcheck source=lib/config.sh
source "${BASH_SOURCE[0]%/*}/config.sh"

# Source state for log_msg.
# shellcheck source=lib/state.sh
source "${BASH_SOURCE[0]%/*}/state.sh"

# Source tasks for detect_tasks_file.
# shellcheck source=lib/tasks.sh
source "${BASH_SOURCE[0]%/*}/tasks.sh"

# Required external commands. _get_install_hint gives the install hint for each.
readonly _PREFLIGHT_DEPS="git jq gh timeout parallel"

# --- Dependency Checks ---

# Get the install hint for a missing dependency.
_get_install_hint() {
  local cmd="$1"
  case "$cmd" in
    timeout) echo "brew install coreutils (macOS does not include GNU timeout)" ;;
    gh)      echo "brew install gh" ;;
    jq)      echo "brew install jq" ;;
    git)     echo "Install via Xcode Command Line Tools: xcode-select --install" ;;
    parallel) echo "brew install parallel" ;;
    claude)  echo "See https://docs.anthropic.com/en/docs/claude-code" ;;
    *)       echo "Install $cmd and ensure it is on PATH" ;;
  esac
}

# Check that a single command is available on PATH.
_check_command() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1
}

# Check all required external dependencies and log each missing dependency.
# Return 0 if all are present. Return 1 if any are missing.
check_dependencies() {
  local project_dir="${1:-.}"
  local claude_cmd="${AUTOPILOT_CLAUDE_CMD:-claude}"
  local missing=0

  # Check the configured claude command.
  if ! _check_command "$claude_cmd"; then
    log_msg "$project_dir" "ERROR" \
      "Missing dependency: ${claude_cmd} — $(_get_install_hint "claude")"
    missing=1
  fi

  # Check the standard dependencies.
  local dep
  for dep in $_PREFLIGHT_DEPS; do
    if ! _check_command "$dep"; then
      log_msg "$project_dir" "ERROR" \
        "Missing dependency: ${dep} — $(_get_install_hint "$dep")"
      missing=1
    fi
  done

  return "$missing"
}

# --- Git Checks ---

# Verify that the project directory is inside a Git repository.
check_git_repo() {
  local project_dir="${1:-.}"

  if ! git -C "$project_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    log_msg "$project_dir" "ERROR" \
      "Not a git repository: ${project_dir}"
    return 1
  fi
}

# Verify that the Git working tree has no uncommitted changes.
check_clean_worktree() {
  local project_dir="${1:-.}"

  if ! git -C "$project_dir" diff --quiet 2>/dev/null; then
    log_msg "$project_dir" "WARNING" \
      "Unstaged changes detected in working tree"
    return 1
  fi

  if ! git -C "$project_dir" diff --cached --quiet 2>/dev/null; then
    log_msg "$project_dir" "WARNING" \
      "Staged uncommitted changes detected in working tree"
    return 1
  fi
}

# --- GitHub Auth ---

# Verify that the gh CLI is authenticated.
check_gh_auth() {
  local project_dir="${1:-.}"

  if ! gh auth status >/dev/null 2>&1; then
    log_msg "$project_dir" "ERROR" \
      "GitHub CLI not authenticated — run: gh auth login"
    return 1
  fi
}

# --- File Checks ---

# Use detect_tasks_file to verify that the tasks file exists.
check_tasks_file() {
  local project_dir="${1:-.}"

  if ! detect_tasks_file "$project_dir" >/dev/null 2>&1; then
    log_msg "$project_dir" "ERROR" \
      "No tasks file found — create tasks.md or set AUTOPILOT_TASKS_FILE"
    return 1
  fi
}

# Verify CLAUDE.md exists in the project directory.
check_claude_md() {
  local project_dir="${1:-.}"

  if [[ ! -f "${project_dir}/CLAUDE.md" ]]; then
    log_msg "$project_dir" "ERROR" \
      "CLAUDE.md not found in ${project_dir} — required for agent context"
    return 1
  fi
}

# --- Non-Interactive Mode ---

# Check if stdin is a TTY (interactive terminal).
is_interactive() {
  [[ -t 0 ]]
}

# Check permission flags when running non-interactively, such as under cron or in a pipe.
check_noninteractive_permissions() {
  local project_dir="${1:-.}"
  local flags="${AUTOPILOT_CLAUDE_FLAGS:-}"

  if is_interactive; then
    return 0
  fi

  # Non-interactive mode requires an exact match for the whole --dangerously-skip-permissions flag.
  if [[ " $flags " != *" --dangerously-skip-permissions "* ]]; then
    log_msg "$project_dir" "CRITICAL" \
      "Non-interactive mode detected but AUTOPILOT_CLAUDE_FLAGS lacks --dangerously-skip-permissions — Claude will hang waiting for permission approval. Set AUTOPILOT_CLAUDE_FLAGS=\"--dangerously-skip-permissions\" in autopilot.conf or environment."
    return 1
  fi
}

# --- Launchd PATH Validation ---

# Dependencies to validate in the launchd PATH.
readonly _LAUNCHD_PATH_DEPS="claude gh jq git timeout"

# Find launchd plist files whose WorkingDirectory matches the project directory.
_find_project_plists() {
  local project_dir="$1"
  local launch_agents_dir="${HOME}/Library/LaunchAgents"
  local plist_file working_dir

  [[ ! -d "$launch_agents_dir" ]] && return 0

  for plist_file in "$launch_agents_dir"/com.*.plist; do
    [[ ! -f "$plist_file" ]] && continue
    working_dir="$(_extract_plist_working_dir "$plist_file")"
    if [[ "$working_dir" == "$project_dir" ]]; then
      echo "$plist_file"
    fi
  done
}

# Extract the WorkingDirectory value from a plist file.
_extract_plist_working_dir() {
  local plist_file="$1"
  sed -n '/<key>WorkingDirectory<\/key>/{ n; s/.*<string>\(.*\)<\/string>.*/\1/p; }' \
    "$plist_file"
}

# Extract the value of the PATH environment variable from a plist file.
_extract_plist_path() {
  local plist_file="$1"
  # Print the <string> value from the line after <key>PATH</key>. In the generated
  # plists that key is in EnvironmentVariables.
  sed -n '/<key>PATH<\/key>/{ n; s/.*<string>\(.*\)<\/string>.*/\1/p; }' \
    "$plist_file"
}

# Check whether any directory in the colon-separated PATH contains the command executable.
_command_in_path() {
  local cmd="$1"
  local search_path="$2"
  local dir

  local old_ifs="${IFS}"
  IFS=:
  for dir in $search_path; do
    IFS="${old_ifs}"
    [[ -z "$dir" ]] && continue
    if [[ -x "${dir}/${cmd}" ]]; then
      return 0
    fi
  done
  IFS="${old_ifs}"
  return 1
}

# Validate that required deps are findable under the launchd plist PATH.
# Logs WARNING for each missing dep. Always returns 0 (non-fatal).
check_launchd_path() {
  local project_dir="${1:-.}"
  local plist_files plist_file plist_path
  local dep dep_location dep_dir warned=false

  plist_files="$(_find_project_plists "$project_dir")"
  [[ -z "$plist_files" ]] && return 0

  # Use only the first matching plist for the check.
  read -r plist_file <<< "$plist_files"
  plist_path="$(_extract_plist_path "$plist_file")"
  [[ -z "$plist_path" ]] && return 0

  local claude_cmd="${AUTOPILOT_CLAUDE_CMD:-claude}"

  for dep in $_LAUNCHD_PATH_DEPS; do
    local check_cmd="$dep"
    [[ "$dep" == "claude" ]] && check_cmd="$claude_cmd"

    # Check absolute paths directly. Search PATH for bare command names.
    if [[ "$check_cmd" == /* ]]; then
      [[ -x "$check_cmd" ]] && continue
    else
      _command_in_path "$check_cmd" "$plist_path" && continue
    fi

    # If the command is missing from the launchd PATH, find its location for the warning.
    dep_location="$(command -v "$check_cmd" 2>/dev/null || true)"
    if [[ -n "$dep_location" ]]; then
      dep_dir="${dep_location%/*}"
      log_msg "$project_dir" "WARNING" \
        "${check_cmd} found at ${dep_location} but ${dep_dir} is not in the launchd plist PATH — launchd agents will fail. Run 'autopilot-schedule' to regenerate plists."
    else
      log_msg "$project_dir" "WARNING" \
        "${check_cmd} not found on PATH or in the launchd plist PATH — launchd agents will fail. Run 'autopilot-schedule' to regenerate plists."
    fi
    warned=true
  done

  if [[ "$warned" == true ]]; then
    log_msg "$project_dir" "WARNING" \
      "Launchd PATH check: some dependencies missing from plist ${plist_file##*/} (continuing)"
  fi

  return 0
}

# --- Worktree Compatibility ---

# Find tracked symlinks that resolve outside the repository root.
# Print each matching symlink path on a separate line.
# Return 0 if none match, 1 if any match, or 2 if the directory is outside a Git repository.
check_worktree_compatibility() {
  local project_dir="${1:-.}"
  local repo_root
  repo_root="$(git -C "$project_dir" rev-parse --show-toplevel 2>/dev/null)" || {
    log_msg "$project_dir" "WARNING" \
      "Cannot determine repo root — skipping symlink compatibility check"
    return 2
  }

  local escaping_symlinks=()
  local line target resolved_target symlink_path full_path symlink_dir

  # Find tracked symlinks (mode 120000) via git ls-files.
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    # Format: "120000 <hash> <stage>\t<path>"
    symlink_path="${line#*	}"
    full_path="${repo_root}/${symlink_path}"

    [[ ! -L "$full_path" ]] && continue

    target="$(readlink "$full_path" 2>/dev/null)" || continue

    # Resolve relative targets against the symlink's parent directory.
    if [[ "$target" != /* ]]; then
      symlink_dir="$(cd "${full_path%/*}" 2>/dev/null && pwd)" || continue
      # Try cd for directory symlinks. If cd fails, resolve the target as a file.
      resolved_target="$(cd "${symlink_dir}/${target}" 2>/dev/null && pwd)" || {
        # For a file symlink, use cd to get the canonical path of the target's
        # parent directory. Then append the file name.
        local _combined="${symlink_dir}/${target}"
        resolved_target="$(cd "${_combined%/*}" 2>/dev/null && pwd)/${target##*/}" || continue
      }
    else
      resolved_target="$target"
    fi

    # Check whether the resolved target is outside the repository root. The trailing slash
    # prevents a sibling such as ${repo_root}2 from matching the repository path.
    if [[ "$resolved_target" != "${repo_root}" && "$resolved_target" != "${repo_root}/"* ]]; then
      escaping_symlinks+=("$symlink_path")
    fi
  done < <(git -C "$project_dir" ls-files -s 2>/dev/null | grep '^120000')

  if [[ ${#escaping_symlinks[@]} -gt 0 ]]; then
    local symlink_list
    printf -v symlink_list '%s, ' "${escaping_symlinks[@]}"
    symlink_list="${symlink_list%, }"
    log_msg "$project_dir" "WARNING" \
      "Symlinks escaping repo root found: ${symlink_list}. Worktrees may break these."
    printf '%s\n' "${escaping_symlinks[@]}"
    return 1
  fi

  return 0
}

# --- Main Entry Point ---

# Run all preflight checks. Return 0 if all pass or 1 on the first failure.
run_preflight() {
  local project_dir="${1:-.}"

  log_msg "$project_dir" "INFO" "Running preflight checks"

  # Run the critical non-interactive permission check first. Stop preflight immediately if it fails.
  if ! check_noninteractive_permissions "$project_dir"; then
    return 1
  fi

  if ! check_dependencies "$project_dir"; then
    log_msg "$project_dir" "ERROR" "Preflight failed: missing dependencies"
    return 1
  fi

  if ! check_git_repo "$project_dir"; then
    log_msg "$project_dir" "ERROR" "Preflight failed: not a git repo"
    return 1
  fi

  if ! check_clean_worktree "$project_dir"; then
    log_msg "$project_dir" "WARNING" "Preflight: dirty working tree (continuing)"
  fi

  if ! check_gh_auth "$project_dir"; then
    log_msg "$project_dir" "ERROR" "Preflight failed: gh not authenticated"
    return 1
  fi

  if ! check_tasks_file "$project_dir"; then
    log_msg "$project_dir" "ERROR" "Preflight failed: no tasks file"
    return 1
  fi

  if ! check_claude_md "$project_dir"; then
    log_msg "$project_dir" "ERROR" "Preflight failed: CLAUDE.md missing"
    return 1
  fi

  # The launchd PATH check logs warnings without failing preflight.
  check_launchd_path "$project_dir"

  log_msg "$project_dir" "INFO" "Preflight checks passed"
  return 0
}
