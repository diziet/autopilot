#!/usr/bin/env bash
# Claude invocation helpers for Autopilot.
# Shared functions used by all agent-spawning modules: build_claude_cmd,
# extract_claude_text, and run_claude.

# Guard against double-sourcing.
[[ -n "${_AUTOPILOT_CLAUDE_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_CLAUDE_LOADED=1

# Source config for AUTOPILOT_* variables.
# shellcheck source=lib/config.sh
source "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/state.sh
source "${BASH_SOURCE[0]%/*}/state.sh"
# shellcheck source=lib/hooks.sh
source "${BASH_SOURCE[0]%/*}/hooks.sh"

# --- Auth Pre-Check ---

# Run a lightweight probe to check whether a Claude account is authenticated.
# Args: [config_dir]
# Returns: 0 if authentication succeeds, 1 if authentication fails.
check_claude_auth() {
  local config_dir="${1:-}"
  local claude_cmd="${AUTOPILOT_CLAUDE_CMD:-claude}"
  local timeout_auth="${AUTOPILOT_TIMEOUT_AUTH_CHECK:-10}"

  local exit_code=0
  # shellcheck disable=SC2030  # Intentional: CLAUDE_CONFIG_DIR set in subshell
  (
    unset CLAUDECODE
    if [[ -n "$config_dir" ]]; then
      export CLAUDE_CONFIG_DIR="$config_dir"
    fi
    timeout "$timeout_auth" "$claude_cmd" -p "echo ok" --max-turns 1 \
      --output-format text
  ) >/dev/null 2>&1 || exit_code=$?

  return "$exit_code"
}

# Derive the account number from a config dir path (e.g. ~/.claude-account1 → 1).
_extract_account_number() {
  local config_dir="$1"
  if [[ "$config_dir" =~ account([0-9]+) ]]; then
    echo "${BASH_REMATCH[1]}"
    return 0
  fi
  return 1
}

# Get the alternate config dir by swapping account number (1↔2).
_get_alternate_config_dir() {
  local config_dir="$1"
  local account_num
  account_num="$(_extract_account_number "$config_dir")" || return 1

  local alt_num
  if [[ "$account_num" -eq 1 ]]; then
    alt_num=2
  elif [[ "$account_num" -eq 2 ]]; then
    alt_num=1
  else
    return 1
  fi

  echo "${config_dir/account${account_num}/account${alt_num}}"
}

# Create a PAUSE file to halt the pipeline.
_create_pause_file() {
  local project_dir="$1"
  local reason="$2"
  local pause_file="${project_dir}/.autopilot/PAUSE"

  mkdir -p "${project_dir}/.autopilot"
  echo "$reason" > "$pause_file"
}

# Check authentication for the primary account and use the fallback if enabled and needed.
# Args: primary_config_dir agent_label project_dir
# Print the selected account's config directory to stdout.
# Returns: 0 on success, 1 if authentication fails for all accounts tried.
resolve_config_dir_with_fallback() {
  local primary_dir="$1"
  local agent_label="$2"
  local project_dir="${3:-.}"
  local fallback_enabled="${AUTOPILOT_AUTH_FALLBACK:-true}"

  # Try primary account.
  if check_claude_auth "$primary_dir"; then
    echo "$primary_dir"
    return 0
  fi

  local primary_num=""
  primary_num="$(_extract_account_number "$primary_dir")" || true
  local primary_desc="account ${primary_num:-unknown}"
  log_msg "$project_dir" "CRITICAL" \
    "Claude auth failed for ${primary_desc} — run /login for CLAUDE_CONFIG_DIR=${primary_dir}"

  # Fallback disabled — fail immediately.
  if [[ "$fallback_enabled" != "true" ]]; then
    return 1
  fi

  # Try alternate account.
  local alt_dir
  alt_dir="$(_get_alternate_config_dir "$primary_dir")" || {
    log_msg "$project_dir" "ERROR" \
      "Cannot derive alternate config dir from ${primary_dir}"
    return 1
  }

  local alt_num=""
  alt_num="$(_extract_account_number "$alt_dir")" || true

  if check_claude_auth "$alt_dir"; then
    log_msg "$project_dir" "WARNING" \
      "Account ${primary_num:-unknown} auth failed — falling back to account ${alt_num:-unknown} for ${agent_label} spawn"
    echo "$alt_dir"
    return 0
  fi

  # Both accounts failed authentication. Create the PAUSE file to pause the pipeline.
  log_msg "$project_dir" "CRITICAL" \
    "All Claude accounts failed auth — pipeline paused. Re-authenticate and remove PAUSE to resume."
  _create_pause_file "$project_dir" \
    "All Claude accounts failed auth. Re-authenticate and remove this file to resume."
  return 1
}

# --- Internal Helpers ---

# Store the base Claude command and its arguments in _BASE_CMD_ARGS.
# Read AUTOPILOT_CLAUDE_CMD, AUTOPILOT_CLAUDE_FLAGS, AUTOPILOT_CLAUDE_MODEL,
# AUTOPILOT_CLAUDE_EFFORT, and AUTOPILOT_CLAUDE_OUTPUT_FORMAT.
# The caller must declare local -a _BASE_CMD_ARGS=()
_build_base_cmd_args() {
  local cmd="${AUTOPILOT_CLAUDE_CMD:-claude}"
  local flags="${AUTOPILOT_CLAUDE_FLAGS:-}"
  # Prefer a scoped per-step override (set by spawn sites via dynamic scoping),
  # falling back to the global model. Resolution lives in resolve_agent_model.
  local model="${AUTOPILOT_MODEL_OVERRIDE:-${AUTOPILOT_CLAUDE_MODEL:-}}"
  local effort="${AUTOPILOT_CLAUDE_EFFORT:-}"
  local output_format="${AUTOPILOT_CLAUDE_OUTPUT_FORMAT:-json}"

  _BASE_CMD_ARGS+=("$cmd")

  # Split flags on whitespace without glob expansion.
  if [[ -n "$flags" ]]; then
    local -a flag_array
    IFS=' ' read -ra flag_array <<< "$flags"
    _BASE_CMD_ARGS+=("${flag_array[@]}")
  fi

  # Append model selection if configured.
  if [[ -n "$model" ]]; then
    _BASE_CMD_ARGS+=("--model" "$model")
  fi

  # If effort is empty, omit --effort so the account's settings.json applies.
  if [[ -n "$effort" ]]; then
    _BASE_CMD_ARGS+=("--effort" "$effort")
  fi

  _BASE_CMD_ARGS+=("--output-format" "$output_format")
}

# --- Per-Step Model Resolution ---

# Look up a persona's model in AUTOPILOT_REVIEWER_MODELS.
# The map is a comma-separated list of persona=model pairs (e.g.
# "security=sonnet,design=opus"). Print the matching model or nothing if
# the persona is absent. At config load, _validate_reviewer_models_map in
# lib/config.sh validates and normalizes the map once. All entries are valid,
# so this lookup logs no warnings. The lookup works in Bash 3.2.
_lookup_reviewer_model_map() {
  local persona="$1"
  local map="${AUTOPILOT_REVIEWER_MODELS:-}"
  [[ -z "$map" ]] && return 0

  local -a entries=()
  IFS=',' read -ra entries <<< "$map"

  local entry key value
  for entry in "${entries[@]}"; do
    [[ -z "$entry" ]] && continue
    key="${entry%%=*}"
    value="${entry#*=}"
    if [[ "$key" == "$persona" ]]; then
      echo "$value"
      return 0
    fi
  done

  return 0
}

# Select the model for an agent step.
# Precedence: persona (reviewer only) > agent > global AUTOPILOT_CLAUDE_MODEL.
# Args: agent [persona]
# Print the selected model or an empty string to use the CLI default.
resolve_agent_model() {
  local agent="$1"
  local persona="${2:-}"
  local model=""

  case "$agent" in
    coder) model="${AUTOPILOT_CODER_MODEL:-}" ;;
    fixer) model="${AUTOPILOT_FIXER_MODEL:-}" ;;
    merger) model="${AUTOPILOT_MERGER_MODEL:-}" ;;
    reviewer)
      if [[ -n "$persona" ]]; then
        model="$(_lookup_reviewer_model_map "$persona")"
      fi
      [[ -z "$model" ]] && model="${AUTOPILOT_REVIEWER_MODEL:-}"
      ;;
  esac

  # Fall back to the global model when no per-step override applies.
  [[ -z "$model" ]] && model="${AUTOPILOT_CLAUDE_MODEL:-}"

  echo "$model"
}

# --- Command Construction ---

# Build the Claude CLI command from the configuration.
# Print the command to stdout with spaces between arguments.
# Use the string only for logging and display. Do not execute it.
build_claude_cmd() {
  local -a _BASE_CMD_ARGS=()
  _build_base_cmd_args
  echo "${_BASE_CMD_ARGS[*]}"
}

# --- JSON Output Parsing ---

# Extract the .result text field from Claude's JSON output.
# Read from the specified file or from stdin if the caller omits the path.
extract_claude_text() {
  local input_file="${1:-}"
  local json_content

  if [[ -n "$input_file" ]]; then
    if [[ ! -f "$input_file" ]]; then
      echo ""
      return 1
    fi
    json_content="$(<"$input_file")"
  else
    json_content="$(cat)"
  fi

  if [[ -z "$json_content" ]]; then
    echo ""
    return 1
  fi

  local result
  result="$(jq -r '.result // empty' <<< "$json_content" 2>/dev/null)"

  if [[ -z "$result" ]]; then
    echo ""
    return 1
  fi

  echo "$result"
}

# --- Prompt File Reading ---

# The coder, fixer, and other agents use this function to read prompt templates from disk.
_read_prompt_file() {
  local prompt_file="$1"
  local project_dir="${2:-.}"

  if [[ ! -f "$prompt_file" ]]; then
    log_msg "$project_dir" "ERROR" "Prompt file not found: ${prompt_file}"
    return 1
  fi

  cat "$prompt_file"
}

# --- Resolved Model Extraction ---

# Extract the resolved Claude model from an agent's JSON output file.
# Use the .modelUsage keys (e.g. "claude-opus-4-8") or, if unavailable,
# the top-level .model string. Print an empty string if the file or model is missing.
# The optional mode argument controls which .modelUsage keys to print.
#   "all" (default) joins all keys in alphabetical order for log lines.
#   "primary" uses the first key in insertion order so the PR footer names
#   the primary model instead of a subagent's model.
_extract_resolved_model() {
  local output_file="$1"
  local mode="${2:-all}"

  if [[ ! -f "$output_file" ]]; then
    echo ""
    return 0
  fi

  local usage_filter
  if [[ "$mode" == "primary" ]]; then
    usage_filter='.modelUsage | keys_unsorted | .[0] // empty'
  else
    usage_filter='.modelUsage | keys | join(",") // empty'
  fi

  local model
  model="$(jq -r "$usage_filter" "$output_file" 2>/dev/null)"
  if [[ -z "$model" ]]; then
    model="$(jq -r '.model // empty' "$output_file" 2>/dev/null)"
  fi

  echo "$model"
}

# --- Effort Resolution ---

# Resolve the effort level for attribution/logging. Best-effort, never fails.
# Prefers AUTOPILOT_CLAUDE_EFFORT; otherwise reads .effortLevel from the agent's
# config dir settings.json (falling back to ~/.claude); echoes empty if neither.
# Args: [config_dir]
_resolve_effort_level() {
  local config_dir="${1:-}"

  if [[ -n "${AUTOPILOT_CLAUDE_EFFORT:-}" ]]; then
    echo "$AUTOPILOT_CLAUDE_EFFORT"
    return 0
  fi

  if [[ -z "$config_dir" ]]; then
    config_dir="${HOME}/.claude"
  fi

  local settings_file="${config_dir}/settings.json"
  if [[ ! -f "$settings_file" ]]; then
    echo ""
    return 0
  fi

  local effort
  effort="$(jq -r '.effortLevel // empty' "$settings_file" 2>/dev/null)"
  echo "$effort"
}

# Map the agent label to the config directory used to start the agent.
# Reviewer and merger agents use AUTOPILOT_REVIEWER_CONFIG_DIR.
# All others (Coder, Fixer, FixTests, spec review) use AUTOPILOT_CODER_CONFIG_DIR.
# Accept both label formats. _log_agent_result passes capitalized labels
# ("Coder", "Merger"). build_model_attribution passes lowercase filename
# prefixes ("reviewer-<persona>", "merger").
# Echo the config directory or an empty string if the variable is unset.
# Args: agent_label
_resolve_agent_config_dir() {
  local agent_label="$1"

  case "$agent_label" in
    [Rr]eviewer* | [Mm]erger*)
      echo "${AUTOPILOT_REVIEWER_CONFIG_DIR:-}"
      ;;
    *)
      echo "${AUTOPILOT_CODER_CONFIG_DIR:-}"
      ;;
  esac
}

# --- Model Attribution Rendering ---

# Build a one-line model-attribution footer for a PR-visible comment.
# Locates .autopilot/logs/<agent_label>-task-<N>.json, resolves the model in
# "primary" mode, falls back to AUTOPILOT_CLAUDE_MODEL, and echoes a line like
# "_<Verb> by <model> (<effort> effort) via autopilot._". The effort is resolved
# from the agent's own config dir so it matches the run; it is omitted when no
# effort is resolvable. Echoes nothing (best-effort) when no task number is given
# or no model is resolvable, so callers can omit the footer without their own guard.
build_model_attribution() {
  local project_dir="$1"
  local agent_label="$2"
  local task_number="$3"
  local verb="$4"

  # Without a task number, skip both the log lookup and the AUTOPILOT_CLAUDE_MODEL fallback.
  if [[ -z "$task_number" ]]; then
    return 0
  fi

  local output_file="${project_dir}/.autopilot/logs/${agent_label}-task-${task_number}.json"
  local model
  # "primary" mode attributes the primary model, not a joined subagent list.
  model="$(_extract_resolved_model "$output_file" "primary")"

  if [[ -z "$model" ]]; then
    model="${AUTOPILOT_CLAUDE_MODEL:-}"
  fi

  if [[ -z "$model" ]]; then
    return 0
  fi

  # Read the effort level from the agent's config directory so the footer
  # matches the effort used for the run and recorded in the .autopilot log.
  local effort agent_config_dir
  agent_config_dir="$(_resolve_agent_config_dir "$agent_label")"
  effort="$(_resolve_effort_level "$agent_config_dir")"

  if [[ -n "$effort" ]]; then
    printf '_%s by %s (%s effort) via autopilot._' "$verb" "$model" "$effort"
  else
    printf '_%s by %s via autopilot._' "$verb" "$model"
  fi
}

# --- Agent Result Logging ---

# Log an agent result: INFO on success, WARNING on timeout (exit 124), ERROR
# otherwise. Shared by coder, fixer, etc.
_log_agent_result() {
  local project_dir="$1"
  local agent_label="$2"
  local task_number="$3"
  local exit_code="$4"
  local output_file="$5"
  local extra_context="${6:-}"

  local suffix=""
  if [[ -n "$extra_context" ]]; then
    suffix=", ${extra_context}"
  fi

  if [[ "$exit_code" -eq 0 ]]; then
    log_msg "$project_dir" "INFO" \
      "${agent_label} completed task ${task_number}${suffix}"
  elif [[ "$exit_code" -eq 124 ]]; then
    log_msg "$project_dir" "WARNING" \
      "${agent_label} timed out on task ${task_number}${suffix} (output: ${output_file})"
  else
    log_msg "$project_dir" "ERROR" \
      "${agent_label} failed on task ${task_number}${suffix} (exit=${exit_code}, output: ${output_file})"
  fi

  # Log the session ID and the resolved model when the output file has them.
  if [[ -f "$output_file" ]]; then
    local session_id
    session_id="$(jq -r '.session_id // empty' "$output_file" 2>/dev/null)"
    if [[ -n "$session_id" ]]; then
      log_msg "$project_dir" "INFO" \
        "Session ID for ${agent_label} task ${task_number}: ${session_id}"
    fi

    local model
    model="$(_extract_resolved_model "$output_file")"
    if [[ -n "$model" ]]; then
      local effort effort_suffix="" agent_config_dir
      agent_config_dir="$(_resolve_agent_config_dir "$agent_label")"
      effort="$(_resolve_effort_level "$agent_config_dir")"
      [[ -n "$effort" ]] && effort_suffix=" (effort: ${effort})"
      log_msg "$project_dir" "INFO" \
        "Model for ${agent_label} task ${task_number}: ${model}${effort_suffix}"
    fi
  fi
}

# --- Claude Execution ---

# Run Claude with a timeout and isolate it from CLAUDECODE.
# Args: timeout_seconds prompt [config_dir] [extra_args...]
# Print the output file path to stdout. Write Claude's stderr to "${output_file}.err".
# Returns: Claude's exit code or 124 on timeout.
run_claude() {
  local timeout_seconds="$1"
  local prompt="$2"
  local config_dir="${3:-}"
  shift 3 2>/dev/null || shift $#

  local output_file
  output_file="$(mktemp "${TMPDIR:-/tmp}/autopilot-claude.XXXXXX")"
  local error_file="${output_file}.err"

  local -a _BASE_CMD_ARGS=()
  _build_base_cmd_args

  local -a cmd_args=("${_BASE_CMD_ARGS[@]}")

  if [[ $# -gt 0 ]]; then
    cmd_args+=("$@")
  fi

  cmd_args+=("--print" "$prompt")

  local exit_code=0

  # Run with CLAUDECODE unset for session isolation, in a subshell.
  # Stdout (JSON) and stderr (diagnostics) go to separate files.
  # shellcheck disable=SC2031,SC2030  # Intentional: CLAUDE_CONFIG_DIR set in subshell
  (
    unset CLAUDECODE
    if [[ -n "$config_dir" ]]; then
      export CLAUDE_CONFIG_DIR="$config_dir"
    fi
    # cd to _AGENT_WORK_DIR when it is set, so Claude runs inside the worktree.
    if [[ -n "${_AGENT_WORK_DIR:-}" ]]; then
      cd "$_AGENT_WORK_DIR" || exit 1
    fi
    timeout "$timeout_seconds" "${cmd_args[@]}"
  ) > "$output_file" 2>"$error_file" || exit_code=$?

  echo "$output_file"
  return "$exit_code"
}

# --- Claude Run-and-Extract Lifecycle ---

# Run Claude and extract the response text in one call.
# Call run_claude, check its exit code, call extract_claude_text, then clean up.
# Args: timeout_seconds prompt [config_dir] [extra_args...]
# Print the extracted text to stdout. Print nothing on failure.
# Returns: 0 on success or 1 if Claude fails or the response is empty.
_run_claude_and_extract() {
  local timeout_seconds="$1"
  local prompt="$2"
  local config_dir="${3:-}"
  shift 3 2>/dev/null || shift $#

  local output_file exit_code=0
  output_file="$(run_claude "$timeout_seconds" "$prompt" "$config_dir" "$@")" || exit_code=$?

  if [[ "$exit_code" -ne 0 ]]; then
    rm -f "$output_file" "${output_file}.err"
    return 1
  fi

  local text
  text="$(extract_claude_text "$output_file")" || true
  rm -f "$output_file" "${output_file}.err"

  if [[ -z "$text" ]]; then
    return 1
  fi

  echo "$text"
}

# --- Agent Output Saving ---

# Save the agent's JSON output so callers can look up the session to resume.
_save_agent_output() {
  local project_dir="$1"
  local agent_name="$2"
  local task_number="$3"
  local output_file="$4"
  local log_dir="${project_dir}/.autopilot/logs"

  mkdir -p "$log_dir"

  local target="${log_dir}/${agent_name}-task-${task_number}.json"
  if [[ -f "$output_file" ]]; then
    cp -f "$output_file" "$target"
  fi
}

# --- Session Detection ---

# Derive Claude's project session directory from the config and working directories.
# Claude stores sessions in {config_dir}/projects/{slug}/{session}.jsonl
# To form the slug, replace slashes in the absolute working directory path with dashes and remove the leading dash.
_get_claude_session_dir() {
  local config_dir="$1"
  local work_dir="$2"

  if [[ -z "$config_dir" ]]; then
    # shellcheck disable=SC2031  # Reading env var, not subshell-modified copy
    config_dir="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}"
  fi

  # To form the project slug, replace slashes in the absolute path with dashes and remove the leading dash.
  local abs_path slug
  abs_path="$(cd "$work_dir" 2>/dev/null && pwd)" || abs_path="$work_dir"
  slug="${abs_path//\//-}"
  slug="${slug#-}"

  echo "${config_dir}/projects/-${slug}"
}

# Record which .jsonl files exist in the session directory.
# Print one filename per line to stdout.
_snapshot_session_files() {
  local session_dir="$1"

  if [[ ! -d "$session_dir" ]]; then
    return 0
  fi

  # List only .jsonl filenames (no path prefix).
  local f
  for f in "$session_dir"/*.jsonl; do
    if [[ -e "$f" ]]; then
      basename "$f"
    fi
  done
  return 0
}

# Detect a session .jsonl file that appeared after the snapshot.
# Run in the background and write the session ID to a result file.
# Args: session_dir snapshot_file result_file project_dir agent_label task_number
#   [max_wait] (seconds, default 5)
_detect_new_session_file() {
  local session_dir="$1"
  local snapshot_file="$2"
  local result_file="$3"
  local project_dir="$4"
  local agent_label="$5"
  local task_number="$6"
  local max_wait="${7:-5}"

  local elapsed=0
  while [[ "$elapsed" -lt "$max_wait" ]]; do
    sleep 1
    elapsed=$(( elapsed + 1 ))

    if [[ ! -d "$session_dir" ]]; then
      continue
    fi

    # Find new .jsonl files not in the snapshot.
    local f filename
    for f in "$session_dir"/*.jsonl; do
      [[ -e "$f" ]] || continue
      filename="$(basename "$f")"
      if ! grep -qxF "$filename" "$snapshot_file" 2>/dev/null; then
        # Remove the .jsonl extension to get the session ID (UUID).
        local session_id="${filename%.jsonl}"
        echo "$session_id" > "$result_file"
        log_msg "$project_dir" "INFO" \
          "Agent ${agent_label} task ${task_number} running as session ${session_id} — log at ${f}"
        return 0
      fi
    done
  done

  log_msg "$project_dir" "DEBUG" \
    "No session file detected for ${agent_label} task ${task_number} within ${max_wait}s"
  return 0
}

# --- Agent Lifecycle ---

# Install the Stop hooks (lint, test, push), run Claude, then remove the hooks.
# Args: project_dir config_dir agent_label task_number timeout prompt [extra_args...]
# Print the output file path to stdout. Return Claude's exit code.
_run_agent_with_hooks() {
  local project_dir="$1"
  local config_dir="$2"
  local agent_label="$3"
  local task_number="$4"
  local timeout_seconds="$5"
  local prompt="$6"
  shift 6

  local extra_context="${_AGENT_EXTRA_CONTEXT:-}"
  local work_dir="${_AGENT_WORK_DIR:-$project_dir}"

  # Install hooks before starting Claude. Use work_dir so lint and tests run in the worktree.
  install_hooks "$work_dir" "$config_dir" || {
    log_msg "$project_dir" "WARNING" "Failed to install hooks for ${agent_label}"
  }

  log_msg "$project_dir" "INFO" \
    "Spawning ${agent_label} for task ${task_number} (timeout=${timeout_seconds}s)"

  # Record existing session files before starting the agent so we can detect a new session.
  local _session_dir _snapshot_file _session_result_file _detect_pid=""
  _session_dir="$(_get_claude_session_dir "$config_dir" "$work_dir")"
  _snapshot_file="$(mktemp "${TMPDIR:-/tmp}/autopilot-sess-snap.XXXXXX")"
  _session_result_file="$(mktemp "${TMPDIR:-/tmp}/autopilot-sess-res.XXXXXX")"
  _snapshot_session_files "$_session_dir" > "$_snapshot_file"

  # Measure the elapsed wall-clock time for the agent run.
  local _wall_start _wall_end _wall_sec
  _wall_start="$(date +%s)"

  # Launch session detection in the background.
  _detect_new_session_file "$_session_dir" "$_snapshot_file" \
    "$_session_result_file" "$project_dir" "$agent_label" "$task_number" &
  _detect_pid=$!

  local output_file exit_code=0
  output_file="$(run_claude "$timeout_seconds" "$prompt" "$config_dir" \
    "$@")" || exit_code=$?

  _wall_end="$(date +%s)"
  _wall_sec=$(( _wall_end - _wall_start ))

  # Save elapsed wall-clock time for metrics. Use a lowercase label to match _record_agent_usage.
  local _lower_label
  _lower_label="$(printf '%s' "$agent_label" | tr '[:upper:]' '[:lower:]')"
  mkdir -p "${project_dir}/.autopilot/logs"
  echo "$_wall_sec" > "${project_dir}/.autopilot/logs/${_lower_label}-task-${task_number}.walltime"

  # Wait for the background session check to finish before removing its temporary files.
  if [[ -n "$_detect_pid" ]]; then
    wait "$_detect_pid" 2>/dev/null || true
  fi
  rm -f "$_snapshot_file" "$_session_result_file"

  # Clean up hooks after agent finishes (use work_dir to match install_hooks).
  remove_hooks "$work_dir" "$config_dir" || {
    log_msg "$project_dir" "WARNING" "Failed to remove hooks after ${agent_label}"
  }

  _log_agent_result "$project_dir" "$agent_label" "$task_number" \
    "$exit_code" "$output_file" "$extra_context"

  echo "$output_file"
  return "$exit_code"
}
