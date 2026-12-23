#!/usr/bin/env bash
# Config loading for Autopilot.
# Parses autopilot.conf and .autopilot/config.conf (line-by-line, no source).
# Precedence: env var > .autopilot/config.conf > autopilot.conf > built-in default.
# Compatible with Bash 3.2+ (no associative arrays).

# This directive applies to the whole file only while it stays above the first command.
# shellcheck disable=SC2034  # The AUTOPILOT_* defaults set here are read by other modules.

# Source guard — prevent re-defining functions when sourced by multiple lib modules.
[[ -n "${_AUTOPILOT_CONFIG_SH_LOADED:-}" ]] && return 0
_AUTOPILOT_CONFIG_SH_LOADED=1

# List of all known AUTOPILOT_* variable names.
# IMPORTANT: Must start and end with a newline for _is_known_var pattern matching.
_AUTOPILOT_KNOWN_VARS="
AUTOPILOT_CLAUDE_CMD
AUTOPILOT_CLAUDE_FLAGS
AUTOPILOT_CLAUDE_MODEL
AUTOPILOT_CLAUDE_EFFORT
AUTOPILOT_CODER_MODEL
AUTOPILOT_FIXER_MODEL
AUTOPILOT_MERGER_MODEL
AUTOPILOT_REVIEWER_MODEL
AUTOPILOT_REVIEWER_MODELS
AUTOPILOT_CLAUDE_OUTPUT_FORMAT
AUTOPILOT_CODER_CONFIG_DIR
AUTOPILOT_REVIEWER_CONFIG_DIR
AUTOPILOT_SPEC_REVIEW_CONFIG_DIR
AUTOPILOT_TASKS_FILE
AUTOPILOT_CONTEXT_FILES
AUTOPILOT_TIMEOUT_CODER
AUTOPILOT_TIMEOUT_FIXER
AUTOPILOT_TIMEOUT_TEST_GATE
AUTOPILOT_TIMEOUT_REVIEWER
AUTOPILOT_TIMEOUT_REVIEWER_CLAUDE
AUTOPILOT_TIMEOUT_MERGER
AUTOPILOT_TIMEOUT_MERGE
AUTOPILOT_TIMEOUT_SUMMARY
AUTOPILOT_TIMEOUT_DIAGNOSE
AUTOPILOT_TIMEOUT_SPEC_REVIEW
AUTOPILOT_TIMEOUT_FIX_TESTS
AUTOPILOT_TIMEOUT_GH
AUTOPILOT_MAX_RETRIES
AUTOPILOT_MAX_TEST_FIX_RETRIES
AUTOPILOT_STALE_LOCK_MINUTES
AUTOPILOT_MAX_LOG_LINES
AUTOPILOT_MAX_DIFF_BYTES
AUTOPILOT_MAX_SUMMARY_LINES
AUTOPILOT_MAX_SUMMARY_ENTRY_LINES
AUTOPILOT_TEST_CMD
AUTOPILOT_TEST_JOBS
AUTOPILOT_TEST_TIMEOUT
AUTOPILOT_TEST_OUTPUT_TAIL
AUTOPILOT_REVIEWERS
AUTOPILOT_SPEC_REVIEW_INTERVAL
AUTOPILOT_BRANCH_PREFIX
AUTOPILOT_TARGET_BRANCH
AUTOPILOT_MERGE_MODE
AUTOPILOT_MAX_NETWORK_RETRIES
AUTOPILOT_NETWORK_COOLDOWN_SECONDS
AUTOPILOT_MAX_REVIEWER_RETRIES
AUTOPILOT_AUTH_FALLBACK
AUTOPILOT_TIMEOUT_AUTH_CHECK
AUTOPILOT_USE_WORKTREES
AUTOPILOT_WORKTREE_SETUP_CMD
AUTOPILOT_WORKTREE_SETUP_OPTIONAL
AUTOPILOT_MAX_TEST_OUTPUT
AUTOPILOT_REVIEWER_INTERACTIVE
AUTOPILOT_TIMEOUT_REVIEWER_INTERACTIVE
AUTOPILOT_MAX_DIFF_REDUCTION_RETRIES
AUTOPILOT_CODEX_MODEL
AUTOPILOT_CODEX_MIN_CONFIDENCE
AUTOPILOT_TIMEOUT_CODEX
AUTOPILOT_SELF_UPDATE_INTERVAL
AUTOPILOT_WORKTREE_CLEANUP_INTERVAL
AUTOPILOT_WORKTREE_MAX_AGE
AUTOPILOT_FIXER_RESUME_SESSION
AUTOPILOT_IDLE_PULL_INTERVAL
"

# The environment snapshot stores one KEY=VALUE pair per line.
_AUTOPILOT_ENV_SNAPSHOT=""

# Source tracking uses individual _SRC_AUTOPILOT_* variables (no subshells).

# Store the source of a config variable in _SRC_<varname>.
_set_source() {
  local var_name="$1" source_label="$2"
  printf -v "_SRC_${var_name}" '%s' "$source_label"
}

# Get the source of a config variable.
_get_source() {
  local var_name="$1"
  local src_var="_SRC_${var_name}"
  if [[ -n "${!src_var+x}" ]]; then
    echo "${!src_var}"
  else
    echo "default"
  fi
}

# Check if a variable name is in the known vars list.
_is_known_var() {
  local check_name="$1"
  [[ "$_AUTOPILOT_KNOWN_VARS" == *"
${check_name}
"* ]]
}

# Save all existing AUTOPILOT_* environment variables before parsing config files.
_snapshot_env_vars() {
  _AUTOPILOT_ENV_SNAPSHOT=""
  # Bash prefix expansion is ~2x faster than iterating over _AUTOPILOT_KNOWN_VARS.
  # It selects only AUTOPILOT_* variables and excludes internal _AUTOPILOT_* variables.
  local var_name
  for var_name in ${!AUTOPILOT_@}; do
    [[ "$_AUTOPILOT_KNOWN_VARS" == *"
${var_name}
"* ]] || continue
    _AUTOPILOT_ENV_SNAPSHOT+="${var_name}=${!var_name}
"
  done
}

# Set all AUTOPILOT_* variables to their built-in defaults.
_set_defaults() {
  # Claude Code settings
  AUTOPILOT_CLAUDE_CMD="claude"
  AUTOPILOT_CLAUDE_FLAGS=""
  # Pinned to the exact model, not the "opus" alias, so the model does not change when the CLI
  # remaps the alias (it moved from claude-opus-4-8 to claude-opus-5-5 in 2026-09 without a change here).
  AUTOPILOT_CLAUDE_MODEL="claude-opus-5-5"
  # If the effort level is empty, omit the Claude CLI --effort flag.
  # The account's effortLevel in settings.json then applies.
  AUTOPILOT_CLAUDE_EFFORT=""
  # Empty per-step model overrides inherit AUTOPILOT_CLAUDE_MODEL.
  # Use the per-persona model first, then the per-agent model, then the global AUTOPILOT_CLAUDE_MODEL.
  AUTOPILOT_CODER_MODEL=""
  AUTOPILOT_FIXER_MODEL=""
  AUTOPILOT_MERGER_MODEL=""
  AUTOPILOT_REVIEWER_MODEL=""
  # Comma-separated persona=model map, e.g. "security=sonnet,design=opus".
  # Overrides AUTOPILOT_REVIEWER_MODEL for the named personas only.
  AUTOPILOT_REVIEWER_MODELS=""
  AUTOPILOT_CLAUDE_OUTPUT_FORMAT="json"
  AUTOPILOT_CODER_CONFIG_DIR=""
  AUTOPILOT_REVIEWER_CONFIG_DIR=""
  AUTOPILOT_SPEC_REVIEW_CONFIG_DIR=""

  # Task source
  AUTOPILOT_TASKS_FILE=""
  AUTOPILOT_CONTEXT_FILES=""

  # Timeouts (seconds)
  AUTOPILOT_TIMEOUT_CODER=2700
  AUTOPILOT_TIMEOUT_FIXER=900
  AUTOPILOT_TIMEOUT_TEST_GATE=300
  AUTOPILOT_TIMEOUT_REVIEWER=600
  AUTOPILOT_TIMEOUT_REVIEWER_CLAUDE=450
  AUTOPILOT_TIMEOUT_MERGER=600
  AUTOPILOT_TIMEOUT_MERGE=1800
  AUTOPILOT_TIMEOUT_SUMMARY=60
  AUTOPILOT_TIMEOUT_DIAGNOSE=300
  AUTOPILOT_TIMEOUT_SPEC_REVIEW=1200
  AUTOPILOT_TIMEOUT_FIX_TESTS=600
  AUTOPILOT_TIMEOUT_GH=30

  # Limits
  AUTOPILOT_MAX_RETRIES=5
  AUTOPILOT_MAX_TEST_FIX_RETRIES=3
  AUTOPILOT_STALE_LOCK_MINUTES=""
  AUTOPILOT_MAX_LOG_LINES=50000
  AUTOPILOT_MAX_DIFF_BYTES=500000
  AUTOPILOT_MAX_SUMMARY_LINES=50
  AUTOPILOT_MAX_SUMMARY_ENTRY_LINES=20

  # Testing
  AUTOPILOT_TEST_CMD=""
  AUTOPILOT_TEST_JOBS=20
  AUTOPILOT_TEST_TIMEOUT=300
  AUTOPILOT_TEST_OUTPUT_TAIL=80

  # Review
  AUTOPILOT_REVIEWERS="general,dry,performance,security,design"
  AUTOPILOT_SPEC_REVIEW_INTERVAL=5

  # Branches
  AUTOPILOT_BRANCH_PREFIX="autopilot"
  AUTOPILOT_TARGET_BRANCH=""

  # Merging: auto runs `make merge pr=N` when the task worktree's Makefile has a
  # merge rule that runs scripts/merge.py, and squash-merges otherwise.
  AUTOPILOT_MERGE_MODE="auto"

  # Network
  AUTOPILOT_MAX_NETWORK_RETRIES=100
  AUTOPILOT_NETWORK_COOLDOWN_SECONDS=300

  # Auth
  AUTOPILOT_MAX_REVIEWER_RETRIES=5
  AUTOPILOT_AUTH_FALLBACK="true"
  AUTOPILOT_TIMEOUT_AUTH_CHECK=10

  # Worktrees
  AUTOPILOT_USE_WORKTREES="true"
  AUTOPILOT_WORKTREE_SETUP_CMD=""
  AUTOPILOT_WORKTREE_SETUP_OPTIONAL="false"

  # Test output for fixer/test-fixer prompts
  AUTOPILOT_MAX_TEST_OUTPUT=500

  # Interactive reviewer mode
  AUTOPILOT_REVIEWER_INTERACTIVE="false"
  AUTOPILOT_TIMEOUT_REVIEWER_INTERACTIVE=300

  # Diff reduction
  AUTOPILOT_MAX_DIFF_REDUCTION_RETRIES=2

  # Codex reviewer (optional)
  AUTOPILOT_CODEX_MODEL="o4-mini"
  AUTOPILOT_CODEX_MIN_CONFIDENCE="0.7"
  AUTOPILOT_TIMEOUT_CODEX=450

  # Seconds between git fetch checks for self-updates. Set to 0 to disable checks.
  AUTOPILOT_SELF_UPDATE_INTERVAL=300

  # Worktree cleanup (seconds between cleanup runs, max age before removal)
  AUTOPILOT_WORKTREE_CLEANUP_INTERVAL=3600
  AUTOPILOT_WORKTREE_MAX_AGE=86400

  # Fixer session resume (false = cold start by default)
  AUTOPILOT_FIXER_RESUME_SESSION="false"

  # Idle pull interval (seconds between git pull attempts in completed state)
  AUTOPILOT_IDLE_PULL_INTERVAL=300

  # _get_source returns "default" when the corresponding _SRC_ variable is unset.
  # Clear any previously recorded non-default sources.
  local _src_var
  for _src_var in ${!_SRC_AUTOPILOT_@}; do
    unset "$_src_var"
  done
}

# Parse one config file line by line.
# Accept only lines matching ^AUTOPILOT_[A-Z_]+= so the config file cannot run code.
_parse_config_file() {
  local config_file="$1"
  local source_label="$2"

  [[ -f "$config_file" ]] || return 0

  local line key value
  while IFS= read -r line || [[ -n "$line" ]]; do
    # Skip comments and blank lines
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue

    # Accept only lines that match the AUTOPILOT_[A-Z_]+=value pattern.
    if [[ "$line" =~ ^(AUTOPILOT_[A-Z_]+)=(.*) ]]; then
      key="${BASH_REMATCH[1]}"
      value="${BASH_REMATCH[2]}"

      # Remove surrounding single or double quotes.
      if [[ "$value" =~ ^\"(.*)\"$ ]] || [[ "$value" =~ ^\'(.*)\'$ ]]; then
        value="${BASH_REMATCH[1]}"
      fi

      # Only set known variables
      if _is_known_var "$key"; then
        printf -v "$key" '%s' "$value"
        _set_source "$key" "$source_label"
      fi
    fi
  done < "$config_file"
}

# Restore saved environment variables. Their values always override config file values.
_restore_env_vars() {
  local line var_name value
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    var_name="${line%%=*}"
    value="${line#*=}"
    printf -v "$var_name" '%s' "$value"
    _set_source "$var_name" "env"
  done <<< "$_AUTOPILOT_ENV_SNAPSHOT"
}

# Compute stale lock threshold from longest agent timeout + 5 min buffer.
# The merger review and make merge run in one tick, so their sum counts as one.
_compute_stale_lock_minutes() {
  local coder_timeout="${AUTOPILOT_TIMEOUT_CODER:-2700}"
  local fixer_timeout="${AUTOPILOT_TIMEOUT_FIXER:-900}"
  local spec_timeout="${AUTOPILOT_TIMEOUT_SPEC_REVIEW:-1200}"
  local merge_tick_timeout=$(( ${AUTOPILOT_TIMEOUT_MERGER:-600} + ${AUTOPILOT_TIMEOUT_MERGE:-1800} ))

  # Find the maximum timeout
  local max_timeout="$coder_timeout"
  [[ "$fixer_timeout" -gt "$max_timeout" ]] && max_timeout="$fixer_timeout"
  [[ "$spec_timeout" -gt "$max_timeout" ]] && max_timeout="$spec_timeout"
  [[ "$merge_tick_timeout" -gt "$max_timeout" ]] && max_timeout="$merge_tick_timeout"

  # Round the maximum timeout up to whole minutes, then add 5 minutes.
  local minutes=$(( (max_timeout + 59) / 60 + 5 ))
  echo "$minutes"
}

# Log each effective config value and its source.
log_effective_config() {
  local var_name value source
  for var_name in $_AUTOPILOT_KNOWN_VARS; do
    [[ -z "$var_name" ]] && continue
    value="${!var_name}"
    source="$(_get_source "$var_name")"
    if [[ "$var_name" = "AUTOPILOT_STALE_LOCK_MINUTES" && -z "$value" ]]; then
      # Show the derived value when not explicitly set
      local derived
      derived="$(_compute_stale_lock_minutes)"
      echo "  ${var_name}=${derived} [derived]"
    elif [[ -z "$value" ]]; then
      echo "  ${var_name}=(empty) [${source}]"
    else
      echo "  ${var_name}=${value} [${source}]"
    fi
  done
}

# Validate and normalize the AUTOPILOT_REVIEWER_MODELS persona=model map once
# when loading config. Drop entries that lack '=' or have an empty model.
# Emit one WARNING per dropped entry. Store only valid pairs so lib/claude.sh
# can look up models without revalidating the map. Works with Bash 3.2.
# The optional project_dir directs warnings to the run's log directory.
_validate_reviewer_models_map() {
  local project_dir="${1:-.}"
  local map="${AUTOPILOT_REVIEWER_MODELS:-}"
  [[ -z "$map" ]] && return 0

  local -a entries=()
  IFS=',' read -ra entries <<< "$map"

  local entry key value
  local -a valid=()
  for entry in "${entries[@]}"; do
    # Trim surrounding whitespace from the entry.
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [[ -z "$entry" ]] && continue

    if [[ "$entry" != *"="* ]]; then
      _config_warn "$project_dir" \
        "Ignoring malformed AUTOPILOT_REVIEWER_MODELS entry (no '='): ${entry}"
      continue
    fi

    key="${entry%%=*}"
    value="${entry#*=}"
    if [[ -z "$value" ]]; then
      _config_warn "$project_dir" \
        "Ignoring AUTOPILOT_REVIEWER_MODELS entry with empty model: ${entry}"
      continue
    fi
    valid+=("${key}=${value}")
  done

  # Rewrite the map as a comma-separated list of valid entries.
  local normalized="" pair
  for pair in "${valid[@]}"; do
    normalized+="${normalized:+,}${pair}"
  done
  AUTOPILOT_REVIEWER_MODELS="$normalized"
}

# Emit a config WARNING, routed to the run log via log_msg when available
# (falls back to stderr when state.sh isn't sourced, e.g. test subprocesses).
_config_warn() {
  local project_dir="$1" message="$2"
  if declare -F log_msg >/dev/null 2>&1; then
    log_msg "$project_dir" "WARNING" "$message"
  else
    echo "WARNING: ${message}" >&2
  fi
}

# Emit a CRITICAL message and fail if either config value is invalid.
# AUTOPILOT_CLAUDE_EFFORT must be empty or one of the allowed levels.
# AUTOPILOT_MERGE_MODE must name a valid merge mode. An empty value is invalid.
_validate_config() {
  # The allowed levels match the values accepted by the Claude CLI --effort flag.
  local valid_efforts="low medium high xhigh max"
  local effort="${AUTOPILOT_CLAUDE_EFFORT:-}"
  if [[ -n "$effort" && " ${valid_efforts} " != *" ${effort} "* ]]; then
    echo "CRITICAL: AUTOPILOT_CLAUDE_EFFORT='${effort}' is invalid — must be one of: ${valid_efforts// /, }" >&2
    return 1
  fi
  local valid_merge_modes="auto make-merge squash"
  local merge_mode="${AUTOPILOT_MERGE_MODE-auto}"
  if [[ " ${valid_merge_modes} " != *" ${merge_mode} "* || -z "$merge_mode" ]]; then
    echo "CRITICAL: AUTOPILOT_MERGE_MODE='${merge_mode}' is invalid — must be one of: ${valid_merge_modes// /, }" >&2
    return 1
  fi
  return 0
}

# Load all config in the order of precedence listed at the top of this file.
# This is the main entry point for loading config.
# Usage: load_config [project_dir]
load_config() {
  # Skip loading config once when test setup has already applied the defaults.
  # The bats test helpers set _AUTOPILOT_TEST_SKIP_LOAD. This call unsets it.
  if [[ -n "${BATS_TEST_DIRNAME:-}" && "${_AUTOPILOT_TEST_SKIP_LOAD:-}" == "1" ]]; then
    unset _AUTOPILOT_TEST_SKIP_LOAD
    return 0
  fi

  local project_dir="${1:-.}"

  # Step 1: Save the current environment variable values
  _snapshot_env_vars

  # Step 2: Set built-in defaults
  _set_defaults

  # Step 3: Parse autopilot.conf in the project root
  _parse_config_file "${project_dir}/autopilot.conf" "autopilot.conf"

  # Step 4: Parse .autopilot/config.conf, which overrides autopilot.conf
  _parse_config_file "${project_dir}/.autopilot/config.conf" ".autopilot/config.conf"

  # Step 5: Restore the saved environment variables so they take precedence
  _restore_env_vars

  # Step 6: Validate and normalize the reviewer model map once at config load.
  # Emit warnings here to avoid repeating them each time a reviewer starts.
  _validate_reviewer_models_map "$project_dir"

  # Step 7: Validate constrained values; fail fast on invalid input.
  _validate_config || return 1

  # Mark config as loaded for subprocess detection.
  _AUTOPILOT_CONFIG_LOADED=1
}
