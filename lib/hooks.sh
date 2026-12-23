#!/usr/bin/env bash
# Coder hooks for Autopilot.
# Installs lint, test and push Stop hooks (`hooks.stop` in Claude's
# settings.json) before the coder or fixer is spawned, and removes them after.

# Skip this file if the shell has already sourced it.
[[ -n "${_AUTOPILOT_HOOKS_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_HOOKS_LOADED=1

# Source config for AUTOPILOT_* variables.
# shellcheck source=lib/config.sh
source "${BASH_SOURCE[0]%/*}/config.sh"

# Source state for log_msg.
# shellcheck source=lib/state.sh
source "${BASH_SOURCE[0]%/*}/state.sh"

# Source detect for framework detection (_detect_lint_cmd, _has_bats, etc.).
# shellcheck source=lib/detect.sh
source "${BASH_SOURCE[0]%/*}/detect.sh"

# Source testgate for test gate constants and functions.
# shellcheck source=lib/testgate.sh
source "${BASH_SOURCE[0]%/*}/testgate.sh"

# Hook description identifiers used in settings.json.
readonly HOOK_DESC_LINT="autopilot-lint-hook"
readonly HOOK_DESC_TEST="autopilot-test-hook"
readonly HOOK_DESC_PUSH="autopilot-push-hook"

# --- Settings File Resolution ---

# Resolve the path to Claude's settings.json for hook installation.
# Use the first nonempty value among config_dir, CLAUDE_CONFIG_DIR, and $HOME/.claude.
resolve_settings_file() {
  local config_dir="${1:-}"
  local base_dir

  if [[ -n "$config_dir" ]]; then
    base_dir="$config_dir"
  elif [[ -n "${CLAUDE_CONFIG_DIR:-}" ]]; then
    base_dir="$CLAUDE_CONFIG_DIR"
  else
    base_dir="${HOME}/.claude"
  fi

  echo "${base_dir}/settings.json"
}

# --- Settings.json Manipulation ---

# Read settings.json. If the file is missing, return an empty object.
_read_settings() {
  local settings_file="$1"

  if [[ -f "$settings_file" ]]; then
    cat "$settings_file"
  else
    echo '{}'
  fi
}

# Write to a temporary file, then use mv to replace settings.json atomically.
_write_settings() {
  local settings_file="$1"
  local content="$2"

  local settings_dir
  settings_dir="${settings_file%/*}"
  mkdir -p "$settings_dir"

  local tmp_file="${settings_file}.tmp.$$"
  echo "$content" > "$tmp_file"
  mv -f "$tmp_file" "$settings_file"
}

# Back up settings.json before modification.
# Skips the copy when a backup already exists: after a crash, settings.json
# still contains the hooks, and copying it would replace the clean backup.
_backup_settings() {
  local settings_file="$1"
  local backup_file="${settings_file}.autopilot-backup"

  if [[ -f "$settings_file" ]] && [[ ! -f "$backup_file" ]]; then
    cp -f "$settings_file" "$backup_file"
  fi
}

# --- Hook Installation ---

# Install the lint, test, and push Stop hooks in Claude's settings.json.
# Back up the existing settings before changing them.
install_hooks() {
  local project_dir="${1:-.}"
  local config_dir="${2:-}"
  local settings_file
  settings_file="$(resolve_settings_file "$config_dir")"

  _backup_settings "$settings_file"

  local current_settings
  current_settings="$(_read_settings "$settings_file")"

  local lint_cmd test_cmd push_cmd
  lint_cmd="$(_build_lint_command "$project_dir")"
  test_cmd="$(_build_test_command "$project_dir")"
  push_cmd="$(_build_push_command "$project_dir")"

  # Merge hooks into settings using jq.
  local new_settings
  new_settings="$(_add_hooks_to_settings "$current_settings" \
    "$lint_cmd" "$test_cmd" "$push_cmd")"

  if [[ -z "$new_settings" ]]; then
    log_msg "$project_dir" "ERROR" "Failed to install hooks: jq merge failed"
    return 1
  fi

  _write_settings "$settings_file" "$new_settings"
  log_msg "$project_dir" "INFO" "Installed coder hooks in ${settings_file}"
}

# Build the lint command for hook installation.
_build_lint_command() {
  local project_dir="${1:-.}"
  local cmd
  cmd="$(_detect_lint_cmd "$project_dir")"
  if [[ -n "$cmd" ]]; then
    echo "cd '${project_dir}' && ${cmd} 2>&1"
  else
    echo "true"
  fi
}

# Build the test command for hook installation.
# For Bats projects, the two-phase runner runs previously failed tests first
# so it can report known failures quickly.
_build_test_command() {
  local project_dir="${1:-.}"
  local test_cmd="${AUTOPILOT_TEST_CMD:-}"

  if [[ -n "$test_cmd" ]]; then
    echo "cd '${project_dir}' && ${test_cmd} 2>&1"
  elif _has_bats "$project_dir"; then
    local twophase_script
    twophase_script="$(_resolve_twophase_script)"
    echo "cd '${project_dir}' && bash '${twophase_script}' '${project_dir}' 2>&1"
  elif [[ -f "${project_dir}/Makefile" ]] && grep -q '^test:' "${project_dir}/Makefile" 2>/dev/null; then
    echo "cd '${project_dir}' && make test 2>&1"
  else
    echo "true"
  fi
}

# Build the Stop hook command that pushes new commits to the PR.
# Redirect git's stderr to .autopilot/push_error.log. If the push fails,
# the command prints a notice and still exits with code 0.
_build_push_command() {
  local project_dir="${1:-.}"
  local err_log="${project_dir}/.autopilot/push_error.log"
  echo "cd '${project_dir}' && git push --no-verify 2>'${err_log}' || { echo \"[autopilot] push failed — see ${err_log}\" >&2; true; }"
}

# Resolve the absolute path to twophase.sh.
# The path must be absolute: it is stored in the hook command, which runs later
# after `cd` to the project directory.
_resolve_twophase_script() {
  local script_dir
  script_dir="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"
  echo "${script_dir}/twophase.sh"
}

# Use jq to add hook entries to the settings JSON.
_add_hooks_to_settings() {
  local settings="$1"
  local lint_cmd="$2"
  local test_cmd="$3"
  local push_cmd="${4:-}"

  local push_entry=""
  if [[ -n "$push_cmd" ]]; then
    # shellcheck disable=SC2016 # $push and $push_desc are jq variables, not shell.
    push_entry=', {"command": $push, "description": $push_desc}'
  fi

  echo "$settings" | jq \
    --arg lint "$lint_cmd" \
    --arg test "$test_cmd" \
    --arg push "$push_cmd" \
    --arg lint_desc "$HOOK_DESC_LINT" \
    --arg test_desc "$HOOK_DESC_TEST" \
    --arg push_desc "$HOOK_DESC_PUSH" \
    '.hooks = (.hooks // {}) |
     .hooks.stop = [(.hooks.stop // [])[] |
       select(.description != $lint_desc and
              .description != $test_desc and
              .description != $push_desc)] +
     [
       {"command": $lint, "description": $lint_desc},
       {"command": $test, "description": $test_desc}'"${push_entry}"'
     ]' 2>/dev/null
}

# --- Hook Removal ---

# Remove autopilot hooks from Claude's settings.json.
# Restore the backup if it exists. Otherwise, remove the hook entries.
remove_hooks() {
  local project_dir="${1:-.}"
  local config_dir="${2:-}"
  local settings_file
  settings_file="$(resolve_settings_file "$config_dir")"

  local backup_file="${settings_file}.autopilot-backup"

  if [[ -f "$backup_file" ]]; then
    mv -f "$backup_file" "$settings_file"
    log_msg "$project_dir" "INFO" "Restored settings from backup: ${settings_file}"
    return 0
  fi

  if [[ ! -f "$settings_file" ]]; then
    return 0
  fi

  # If no backup exists, remove only the autopilot hook entries.
  local current_settings
  current_settings="$(_read_settings "$settings_file")"

  local cleaned
  cleaned="$(_remove_hooks_from_settings "$current_settings")"

  if [[ -n "$cleaned" ]]; then
    _write_settings "$settings_file" "$cleaned"
    log_msg "$project_dir" "INFO" "Removed autopilot hooks from ${settings_file}"
  fi
}

# Use jq to remove autopilot hook entries from the settings JSON.
_remove_hooks_from_settings() {
  local settings="$1"

  echo "$settings" | jq \
    --arg lint_desc "$HOOK_DESC_LINT" \
    --arg test_desc "$HOOK_DESC_TEST" \
    --arg push_desc "$HOOK_DESC_PUSH" \
    'if .hooks and .hooks.stop then
      .hooks.stop = [.hooks.stop[] |
        select(.description != $lint_desc and
               .description != $test_desc and
               .description != $push_desc)]
    else . end
  ' 2>/dev/null
}

# --- Query ---

# Check whether all three autopilot hooks (lint, test, push) are installed.
hooks_installed() {
  local config_dir="${1:-}"
  local settings_file
  settings_file="$(resolve_settings_file "$config_dir")"

  [[ -f "$settings_file" ]] || return 1

  local count
  count="$(jq \
    --arg lint_desc "$HOOK_DESC_LINT" \
    --arg test_desc "$HOOK_DESC_TEST" \
    --arg push_desc "$HOOK_DESC_PUSH" \
    '[.hooks.stop[]? |
      select(.description == $lint_desc or
             .description == $test_desc or
             .description == $push_desc)] | length' \
    "$settings_file" 2>/dev/null)" || return 1

  [[ "$count" -ge 3 ]]
}
