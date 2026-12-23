#!/usr/bin/env bash
# Merge execution for Autopilot's merger. merge_task_pr picks the merge mode
# from AUTOPILOT_MERGE_MODE, then either runs `make merge pr=N` in the task
# worktree (lib/make-merge.sh) or squash-merges via `gh pr merge --squash`.
# Before either, a closed PR is reopened and a draft is marked ready.
# Split from lib/merger.sh to keep files under 400 lines.

# Skip initialization if this script has already been sourced.
[[ -n "${_AUTOPILOT_MERGE_PR_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_MERGE_PR_LOADED=1

# Source dependencies.
# shellcheck source=lib/state.sh
source "${BASH_SOURCE[0]%/*}/state.sh"
# shellcheck source=lib/git-ops.sh
source "${BASH_SOURCE[0]%/*}/git-ops.sh"
# shellcheck source=lib/rebase.sh
source "${BASH_SOURCE[0]%/*}/rebase.sh"
# shellcheck source=lib/gh.sh
source "${BASH_SOURCE[0]%/*}/gh.sh"
# shellcheck source=lib/make-merge.sh
source "${BASH_SOURCE[0]%/*}/make-merge.sh"

# --- Merge Mode ---

# Print the task's merge mode, either make-merge or squash. The default is auto.
# In auto mode, use make-merge if the Makefile in dir has a merge rule that runs
# scripts/merge.py. Otherwise, use squash. load_config rejects other mode values.
resolve_merge_mode() {
  local dir="$1"
  case "${AUTOPILOT_MERGE_MODE:-auto}" in
    squash) echo "squash" ;;
    make-merge) echo "make-merge" ;;
    *)
      if has_make_merge_target "$dir"; then
        echo "make-merge"
      else
        echo "squash"
      fi
      ;;
  esac
}

# Merge an approved task PR in the mode resolve_merge_mode picks.
# Returns 0 when merged, MAKE_MERGE_GATE_FAILED when the make merge gate failed
# on the preview merge, and 1 for any other failure.
merge_task_pr() {
  local project_dir="${1:-.}"
  local task_number="$2"
  local pr_number="$3"

  local task_dir
  task_dir="$(resolve_task_dir "$project_dir" "$task_number")" || return 1

  # If the task worktree is missing, check the project directory for the merge mode.
  # This makes the merge fail instead of bypassing the repo's gate with a squash merge.
  local detect_dir="$task_dir"
  if [[ ! -d "$task_dir" ]]; then
    detect_dir="$project_dir"
  fi

  local mode
  mode="$(resolve_merge_mode "$detect_dir")"
  log_msg "$project_dir" "INFO" \
    "Merge mode for PR #${pr_number}: ${mode} (AUTOPILOT_MERGE_MODE=${AUTOPILOT_MERGE_MODE:-auto})"

  if [[ "$mode" == "squash" ]]; then
    squash_merge_pr "$project_dir" "$pr_number"
    return
  fi

  local repo
  repo="$(get_repo_slug "$project_dir")" || {
    log_msg "$project_dir" "ERROR" "Could not determine repo slug for merge"
    return 1
  }
  _ensure_pr_open_for_merge "$project_dir" "$pr_number" "$repo" || return 1

  make_merge_pr "$project_dir" "$task_number" "$pr_number" "$task_dir"
}

# --- Pre-Merge Checks ---

# Before merging, reopen the PR if it is closed and mark it ready if it is a draft.
_ensure_pr_open_for_merge() {
  local project_dir="$1"
  local pr_number="$2"
  local repo="$3"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"

  local pr_json stderr_file pr_state is_draft
  stderr_file="$(mktemp)"
  if ! pr_json="$(timeout "$timeout_gh" gh pr view "$pr_number" \
    --repo "$repo" --json state,isDraft \
    --jq '{state: .state, isDraft: .isDraft}' 2>"$stderr_file")"; then
    local view_stderr
    view_stderr="$(cat "$stderr_file")"
    rm -f "$stderr_file"
    log_msg "$project_dir" "WARNING" \
      "Could not determine state of PR #${pr_number}${view_stderr:+: ${view_stderr}} — proceeding"
    return 0
  else
    rm -f "$stderr_file"
  fi

  pr_state="$(echo "$pr_json" | jq -r '.state // empty' 2>/dev/null)" || true
  is_draft="$(echo "$pr_json" | jq -r '.isDraft // false' 2>/dev/null)" || true

  if [[ -z "$pr_state" ]]; then
    log_msg "$project_dir" "WARNING" \
      "Could not determine state of PR #${pr_number} — proceeding"
  fi

  if [[ "$pr_state" == "CLOSED" ]]; then
    log_msg "$project_dir" "WARNING" \
      "PR #${pr_number} is closed — attempting reopen"
    local reopen_stderr
    reopen_stderr="$(timeout "$timeout_gh" gh pr reopen "$pr_number" \
      --repo "$repo" 2>&1 1>/dev/null)" || {
      log_msg "$project_dir" "ERROR" \
        "Failed to reopen PR #${pr_number}: ${reopen_stderr}"
      return 1
    }
    # Wait for GitHub to process the reopen.
    sleep 3
  fi

  # Mark a draft PR ready for review before attempting to merge it.
  if [[ "$is_draft" == "true" ]]; then
    log_msg "$project_dir" "WARNING" \
      "PR #${pr_number} is still a draft — converting to ready before merge"
    if ! _run_gh "$project_dir" timeout "$timeout_gh" gh pr ready "$pr_number" \
      --repo "$repo"; then
      log_msg "$project_dir" "ERROR" \
        "Failed to convert draft PR #${pr_number} to ready"
      return 1
    fi
    sleep 3
  fi

  return 0
}

# Poll the mergeable status while it is UNKNOWN, for up to
# AUTOPILOT_MERGE_WAIT_TIMEOUT seconds (default 30). Always returns 0.
_poll_mergeability() {
  local project_dir="$1"
  local pr_number="$2"
  local max_wait="${AUTOPILOT_MERGE_WAIT_TIMEOUT:-30}"
  local poll_interval="${AUTOPILOT_MERGE_POLL_INTERVAL:-5}"

  local status
  status="$(check_pr_mergeable "$project_dir" "$pr_number")"

  if [[ "$status" != "$PR_MERGEABLE_UNKNOWN" ]]; then
    return 0
  fi

  log_msg "$project_dir" "INFO" \
    "PR #${pr_number} mergeable status is UNKNOWN — polling up to ${max_wait}s"

  local elapsed=0
  while [[ "$elapsed" -lt "$max_wait" ]]; do
    sleep "$poll_interval"
    elapsed=$(( elapsed + poll_interval ))
    status="$(check_pr_mergeable "$project_dir" "$pr_number")"
    if [[ "$status" != "$PR_MERGEABLE_UNKNOWN" ]]; then
      log_msg "$project_dir" "INFO" \
        "PR #${pr_number} mergeable status resolved to ${status} after ${elapsed}s"
      return 0
    fi
  done

  log_msg "$project_dir" "WARNING" \
    "PR #${pr_number} mergeable status still UNKNOWN after ${max_wait}s — proceeding"
  return 0
}

# --- Squash Merge ---

# Squash-merge a PR via gh CLI.
squash_merge_pr() {
  local project_dir="${1:-.}"
  local pr_number="$2"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"

  local repo
  repo="$(get_repo_slug "$project_dir")" || {
    log_msg "$project_dir" "ERROR" "Could not determine repo slug for merge"
    return 1
  }

  _ensure_pr_open_for_merge "$project_dir" "$pr_number" "$repo" || return 1

  # Poll mergeability if UNKNOWN.
  _poll_mergeability "$project_dir" "$pr_number"

  log_msg "$project_dir" "INFO" "Squash-merging PR #${pr_number} in ${repo}"

  local merge_stderr
  merge_stderr="$(timeout "$timeout_gh" gh pr merge "$pr_number" \
    --squash --delete-branch \
    --repo "$repo" 2>&1 1>/dev/null)" || {
    log_msg "$project_dir" "ERROR" \
      "Failed to squash-merge PR #${pr_number}: ${merge_stderr}"
    return 1
  }

  log_msg "$project_dir" "INFO" "Successfully merged PR #${pr_number}"
}
