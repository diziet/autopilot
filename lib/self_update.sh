#!/usr/bin/env bash
# Self-update: fast-forward the autopilot install directory to origin/main.
# A marker file limits checks to one per AUTOPILOT_SELF_UPDATE_INTERVAL seconds.

# Prevent the script from being sourced twice.
[[ -n "${_AUTOPILOT_SELF_UPDATE_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_SELF_UPDATE_LOADED=1

# shellcheck source=lib/config.sh
source "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/state.sh
source "${BASH_SOURCE[0]%/*}/state.sh"
# shellcheck source=lib/marker.sh
source "${BASH_SOURCE[0]%/*}/marker.sh"

# Resolve the autopilot install directory from this script's location.
_resolve_install_dir() {
  (
    local self="${BASH_SOURCE[0]}"
    while [[ -L "$self" ]]; do
      local dir
      dir="$(cd "$(dirname "$self")" && pwd)"
      self="$(readlink "$self")"
      [[ "$self" != /* ]] && self="$dir/$self"
    done
    cd "$(dirname "$self")/.." && pwd
  )
}

# Collapse multi-line git stderr to a single line and truncate it to 500 characters.
_format_git_err() {
  local err="$1"
  err="$(printf '%s' "$err" | tr '\n' ' ')"
  if [[ "${#err}" -gt 500 ]]; then
    err="${err:0:500}..."
  fi
  printf '%s' "$err"
}

# Check the install directory for uncommitted changes. Ignore the marker file.
_install_dir_is_dirty() {
  local install_dir="$1"
  local status
  status="$(git -C "$install_dir" status --porcelain 2>/dev/null \
    | grep -v '\.autopilot_self_update$' || true)"
  [[ -n "$status" ]]
}

# Fast-forward the autopilot install directory to origin/main.
# Log the result and always return success so a failed update does not block the caller.
check_self_update() {
  local project_dir="${1:-.}"
  local interval="${AUTOPILOT_SELF_UPDATE_INTERVAL:-300}"

  # An interval of 0 disables self-updates.
  if [[ "$interval" -eq 0 ]]; then
    return 0
  fi

  local install_dir
  install_dir="$(_resolve_install_dir)"
  local marker_file="${install_dir}/.autopilot_self_update"

  # Skip the update check if the last check was less than $interval seconds ago.
  local last_check
  last_check="$(read_marker_timestamp "$marker_file")"
  local now
  now="$(date +%s)"
  local elapsed=$(( now - last_check ))
  if [[ "$elapsed" -lt "$interval" ]]; then
    return 0
  fi

  # Skip the update if the install directory has uncommitted changes.
  if _install_dir_is_dirty "$install_dir"; then
    log_msg "$project_dir" "WARNING" \
      "Self-update skipped: install dir has uncommitted changes (${install_dir})"
    write_marker_timestamp "$marker_file" "$now"
    return 0
  fi

  # Skip if install dir is not on the main branch.
  local current_branch
  current_branch="$(git -C "$install_dir" symbolic-ref --short HEAD 2>/dev/null)"
  if [[ "$current_branch" != "main" ]]; then
    log_msg "$project_dir" "WARNING" \
      "Self-update skipped: install dir not on main branch (on ${current_branch})"
    write_marker_timestamp "$marker_file" "$now"
    return 0
  fi

  # Limit the fetch and fast-forward to 30 seconds each so a hung git call cannot block the tick.
  local old_head
  old_head="$(git -C "$install_dir" rev-parse HEAD 2>/dev/null)"

  local fetch_err
  if ! fetch_err="$(timeout 30 git -C "$install_dir" fetch origin main 2>&1)"; then
    log_msg "$project_dir" "WARNING" \
      "Self-update: git fetch failed (${install_dir}): $(_format_git_err "$fetch_err")"
    write_marker_timestamp "$marker_file" "$now"
    return 0
  fi

  local merge_err
  if ! merge_err="$(timeout 30 git -C "$install_dir" merge --ff-only origin/main 2>&1)"; then
    log_msg "$project_dir" "WARNING" \
      "Self-update: fast-forward merge failed (${install_dir}): $(_format_git_err "$merge_err")"
    write_marker_timestamp "$marker_file" "$now"
    return 0
  fi

  local new_head
  new_head="$(git -C "$install_dir" rev-parse HEAD 2>/dev/null)"

  if [[ "$old_head" != "$new_head" ]]; then
    log_msg "$project_dir" "INFO" \
      "Self-update: updated to ${new_head:0:12} (${install_dir})"
  fi

  write_marker_timestamp "$marker_file" "$now"
  return 0
}
