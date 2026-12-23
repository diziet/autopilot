#!/usr/bin/env bash
# Schedule management: list the installed launchd agents and remove stale plists.
# Sourced by bin/autopilot-schedule.

# Prevent the script from being sourced twice.
[[ -n "${_AUTOPILOT_SCHEDULE_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_SCHEDULE_LOADED=1

# Extract the value of the requested plist element type on the line after the <key> tag.
_extract_plist_element() {
  local plist_file="$1" key="$2" element="$3"
  sed -n "/<key>${key}<\\/key>/{ n; s/.*<${element}>\\(.*\\)<\\/${element}>.*/\\1/p; }" \
    "$plist_file"
}

# Extract a string value following a <key> tag from a plist file.
_extract_plist_value() { _extract_plist_element "$1" "$2" "string"; }

# Extract an integer value following a <key> tag from a plist file.
_extract_plist_integer() { _extract_plist_element "$1" "$2" "integer"; }

# Find all autopilot plist files in LaunchAgents.
_find_all_autopilot_plists() {
  local launch_agents_dir="${HOME}/Library/LaunchAgents"
  [[ ! -d "$launch_agents_dir" ]] && return 0

  local plist_file
  for plist_file in "$launch_agents_dir"/com.autopilot.*.plist; do
    [[ -f "$plist_file" ]] && echo "$plist_file" || true
  done
}

# Find autopilot plists whose WorkingDirectory matches the project directory.
_find_plists_for_project() {
  local project_dir="$1"
  local plist_file working_dir

  while IFS= read -r plist_file; do
    [[ -z "$plist_file" ]] && continue
    working_dir="$(_extract_plist_value "$plist_file" "WorkingDirectory")"
    if [[ "$working_dir" == "$project_dir" ]]; then
      echo "$plist_file"
    fi
  done < <(_find_all_autopilot_plists)
}

# The account follows the last dot in the plist label.
_extract_account_from_label() {
  local label="$1"
  echo "${label##*.}"
}

# The role is the second-to-last dot-separated component of a plist label.
# The old format is com.autopilot.ROLE.ACCOUNT.
# The new format is com.autopilot.PROJECT.ROLE.ACCOUNT.
_extract_role_from_label() {
  local label="$1"
  local without_account="${label%.*}"
  echo "${without_account##*.}"
}

# Print the project name from a new-format label (com.autopilot.PROJECT.ROLE.ACCOUNT).
# Print nothing if the label uses the old format.
_extract_project_from_label() {
  local label="$1"
  local without_prefix="${label#com.autopilot.}"
  # After removing the prefix, old labels have 1 dot (ROLE.ACCOUNT) and new labels have 2 or more (PROJECT.ROLE.ACCOUNT).
  local dots="${without_prefix//[^.]/}"
  if [[ ${#dots} -lt 2 ]]; then
    return 0
  fi
  # Remove the .ROLE.ACCOUNT suffix.
  local without_account="${without_prefix%.*}"
  echo "${without_account%.*}"
}

# Get launchd agent status: "running (PID N)" or "stopped".
_get_agent_status() {
  local label="$1"
  local pid
  # With no argument, launchctl list prints a table (PID, Status, Label);
  # awk picks this label's row.
  pid="$(launchctl list 2>/dev/null | awk -v lbl="$label" '$3 == lbl { print $1 }')" || true
  if [[ -n "$pid" && "$pid" != "-" && "$pid" != "0" ]]; then
    echo "running (PID ${pid})"
  else
    echo "stopped"
  fi
}

# List all installed autopilot launchd agents with details.
list_agents() {
  local plists
  plists="$(_find_all_autopilot_plists)"

  if [[ -z "$plists" ]]; then
    echo "No autopilot launchd agents installed."
    return 0
  fi

  local plist_file label role account project_name project_dir config_dir interval status
  while IFS= read -r plist_file; do
    [[ -z "$plist_file" ]] && continue
    label="$(_extract_plist_value "$plist_file" "Label")"
    role="$(_extract_role_from_label "$label")"
    account="$(_extract_account_from_label "$label")"
    project_name="$(_extract_project_from_label "$label")"
    project_dir="$(_extract_plist_value "$plist_file" "WorkingDirectory")"
    config_dir="$(_extract_plist_value "$plist_file" "CLAUDE_CONFIG_DIR")"
    interval="$(_extract_plist_integer "$plist_file" "StartInterval")"
    status="$(_get_agent_status "$label")"

    echo "Agent: ${label}"
    echo "  Role:             ${role}"
    echo "  Project:          ${project_dir}"
    if [[ -n "$project_name" ]]; then
      echo "  Project name:     ${project_name}"
    fi
    echo "  Account:          ${account}"
    echo "  CLAUDE_CONFIG_DIR: ${config_dir:-(not set)}"
    echo "  Interval:         ${interval}s"
    echo "  Status:           ${status}"
    echo ""
  done <<< "$plists"
}

# Remove existing autopilot agents for a project before installing new ones.
# Removes current-format agents left by an account switch and agents with old-format
# labels (com.autopilot.ROLE.ACCOUNT → com.autopilot.PROJECT.ROLE.ACCOUNT).
cleanup_stale_agents() {
  local project_dir="$1"
  local project_name="$2"
  local dispatcher_account="$3"
  local reviewer_account="$4"
  local plist_file label

  # Keep the labels about to be installed. Any other label for this project is stale.
  local keep_dispatcher keep_reviewer
  keep_dispatcher="com.autopilot.${project_name}.dispatcher.${dispatcher_account}"
  keep_reviewer="com.autopilot.${project_name}.reviewer.${reviewer_account}"

  while IFS= read -r plist_file; do
    [[ -z "$plist_file" ]] && continue
    label="$(_extract_plist_value "$plist_file" "Label")"

    # Skip plists whose labels match the dispatcher or reviewer being installed.
    if [[ "$label" == "$keep_dispatcher" || "$label" == "$keep_reviewer" ]]; then
      continue
    fi

    # Unload the stale or old-format agent and remove its plist.
    launchctl bootout "gui/$(id -u)/${label}" 2>/dev/null || true
    rm -f "$plist_file"
    echo "  Removed stale agent: ${label}"
  done < <(_find_plists_for_project "$project_dir")
}
