#!/usr/bin/env bash
# PR title/body extraction, creation, and detection for Autopilot.
# Split from git-ops.sh to keep files under 400 lines.

# Guard against double-sourcing.
[[ -n "${_AUTOPILOT_GIT_PR_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_GIT_PR_LOADED=1

# Source dependencies.
# shellcheck source=lib/git-ops.sh
source "${BASH_SOURCE[0]%/*}/git-ops.sh"
# shellcheck source=lib/gh.sh
source "${BASH_SOURCE[0]%/*}/gh.sh"

# --- PR Title/Body Extraction ---

# Read the task's raw heading line from the tasks file.
# Return the heading (e.g. "## Task 1: Setup scaffold") or an empty string.
resolve_task_title() {
  local project_dir="${1:-.}"
  local task_number="$2"

  local tasks_file
  tasks_file="$(detect_tasks_file "$project_dir" 2>/dev/null)" || true
  [[ -z "$tasks_file" ]] && return 1

  extract_task_title "$tasks_file" "$task_number" 2>/dev/null
}

# Build the PR title from the heading for the given task number in the tasks file.
# Return "Task N: <title>" on success. Otherwise, call _extract_pr_title.
build_pr_title() {
  local project_dir="${1:-.}"
  local task_number="$2"

  local heading
  heading="$(resolve_task_title "$project_dir" "$task_number")" || true

  if [[ -n "$heading" ]]; then
    local title
    title="$(_parse_title_from_heading "$heading")"
    if [[ -n "$title" ]]; then
      echo "$title"
      return 0
    fi
  fi

  # If the heading yields no title, extract the title from the commit message.
  _extract_pr_title "" "$project_dir"
}

# Parse "Task N: <title>" from a Markdown heading.
# Remove the leading `## ` or `### ` and replace a `PR N` prefix with `Task N`.
_parse_title_from_heading() {
  local heading="$1"

  # Remove the leading Markdown heading markers (## or ###) and whitespace.
  local stripped
  stripped="${heading#\#\#\# }"
  if [[ "$stripped" == "$heading" ]]; then
    stripped="${heading#\#\# }"
  fi

  # Replace the "PR N:" prefix with "Task N:" for consistency.
  if [[ "$stripped" =~ ^PR[[:space:]]+([0-9]+)(.*) ]]; then
    local num="${BASH_REMATCH[1]}"
    local rest="${BASH_REMATCH[2]}"
    stripped="Task ${num}${rest}"
  fi

  if [[ -n "$stripped" ]]; then
    echo "$stripped"
    return 0
  fi

  return 1
}

# Extract PR title from Claude output searching for TITLE: prefix.
# Falls back to the subject of the oldest commit on HEAD that is not on the
# target branch.
_extract_pr_title() {
  local claude_output="$1"
  local project_dir="${2:-.}"

  local title=""
  title="$(_search_title_prefix "$claude_output")" || true

  if [[ -n "$title" ]]; then
    echo "$title"
    return 0
  fi

  title="$(_oldest_commit_message "$project_dir")"
  if [[ -n "$title" ]]; then
    echo "$title"
    return 0
  fi

  echo ""
  return 1
}

# Search the entire text for the TITLE: prefix and return the first match.
_search_title_prefix() {
  local text="$1"
  local line title

  while IFS= read -r line; do
    # Match the case-sensitive TITLE: prefix at the start of a line. Allow whitespace before and after it.
    if [[ "$line" =~ ^[[:space:]]*TITLE:[[:space:]]*(.*) ]]; then
      title="${BASH_REMATCH[1]}"
      title="$(_strip_quotes "$title")"
      if [[ -n "$title" ]]; then
        echo "$title"
        return 0
      fi
    fi
  done <<< "$text"

  return 1
}

# Strip surrounding double or single quotes from a string.
_strip_quotes() {
  local value="$1"

  if [[ "$value" =~ ^\"(.*)\"$ ]] || [[ "$value" =~ ^\'(.*)\'$ ]]; then
    echo "${BASH_REMATCH[1]}"
  else
    echo "$value"
  fi
}

# Print the subject of the oldest commit on HEAD that is not on the target branch.
_oldest_commit_message() {
  local project_dir="${1:-.}"
  local target
  target="$(_resolve_checkout_target "$project_dir")"

  local message
  message="$(git -C "$project_dir" log "${target}..HEAD" \
    --reverse --format='%s' 2>/dev/null | head -1)"

  if [[ -n "$message" ]]; then
    echo "$message"
  fi
}

# Extract PR body from Claude output searching for BODY: prefix.
# Captures everything after the BODY: line until end or next marker.
_extract_pr_body() {
  local claude_output="$1"

  local body=""
  local in_body=false
  local line

  while IFS= read -r line; do
    if [[ "$in_body" == true ]]; then
      # Stop at the next TITLE: or END_BODY line.
      if [[ "$line" =~ ^[[:space:]]*TITLE: ]] || \
         [[ "$line" =~ ^[[:space:]]*END_BODY ]]; then
        break
      fi
      body="${body}${line}
"
    elif [[ "$line" =~ ^[[:space:]]*BODY:[[:space:]]*(.*) ]]; then
      # Start capturing body content.
      local first_line="${BASH_REMATCH[1]}"
      if [[ -n "$first_line" ]]; then
        body="${first_line}
"
      fi
      in_body=true
    fi
  done <<< "$claude_output"

  # Trim all trailing newlines.
  while [[ "$body" == *$'\n' ]]; do
    body="${body%$'\n'}"
  done

  if [[ -n "$body" ]]; then
    echo "$body"
    return 0
  fi

  return 1
}

# --- PR Creation ---

# Create a PR for the task using the gh CLI.
# If the caller omits the title, use build_pr_title to generate it.
create_task_pr() {
  local project_dir="${1:-.}"
  local task_number="$2"
  local title="${3:-}"
  local body="${4:-}"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"
  local target
  target="$(_resolve_checkout_target "$project_dir")"

  # If the title is empty, build it from the task header.
  if [[ -z "$title" ]]; then
    title="$(build_pr_title "$project_dir" "$task_number")" || true
  fi

  if [[ -z "$title" ]]; then
    log_msg "$project_dir" "ERROR" "PR title must not be empty"
    return 1
  fi

  local repo
  repo="$(get_repo_slug "$project_dir")" || {
    log_msg "$project_dir" "ERROR" \
      "Could not determine repo slug for PR creation on task ${task_number}"
    return 1
  }

  local pr_url
  pr_url="$(_run_with_stderr_capture "$project_dir" timeout "$timeout_gh" gh pr create \
    --title "$title" \
    --body "$body" \
    --head "$(build_branch_name "$task_number")" \
    --base "$target" \
    --repo "$repo")" || {
    log_msg "$project_dir" "ERROR" "Failed to create PR for task ${task_number}"
    return 1
  }

  log_msg "$project_dir" "INFO" "Created PR for task ${task_number}: ${pr_url}"
  echo "$pr_url"
}

# Detect an existing open PR for a task branch.
detect_task_pr() {
  local project_dir="${1:-.}"
  local task_number="$2"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"
  local branch_name
  branch_name="$(build_branch_name "$task_number")"

  local repo
  repo="$(get_repo_slug "$project_dir")" || return 1

  local pr_url
  pr_url="$(_run_with_stderr_capture "$project_dir" timeout "$timeout_gh" gh pr view "$branch_name" \
    --json url --jq '.url' \
    --repo "$repo")" || return 1

  if [[ -n "$pr_url" ]]; then
    echo "$pr_url"
    return 0
  fi

  return 1
}

# --- Draft PR Management ---

# Create a draft PR with a placeholder body so the task is visible on GitHub
# while the coder works. Print the PR URL on success.
create_draft_pr() {
  local project_dir="${1:-.}"
  local task_number="$2"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"
  local target
  target="$(_resolve_checkout_target "$project_dir")"

  local title
  title="$(build_pr_title "$project_dir" "$task_number")" || \
    title="Task ${task_number}"

  local branch_name
  branch_name="$(build_branch_name "$task_number")"

  local repo
  repo="$(get_repo_slug "$project_dir")" || {
    log_msg "$project_dir" "ERROR" \
      "Could not determine repo slug for draft PR creation"
    return 1
  }

  local pr_url
  pr_url="$(_run_with_stderr_capture "$project_dir" timeout "$timeout_gh" gh pr create \
    --draft \
    --title "$title" \
    --body "Implementation in progress" \
    --head "$branch_name" \
    --base "$target" \
    --repo "$repo")" || {
    log_msg "$project_dir" "ERROR" "Failed to create draft PR for task ${task_number}"
    return 1
  }

  log_msg "$project_dir" "INFO" "Created draft PR for task ${task_number}: ${pr_url}"
  echo "$pr_url"
}

# Mark a draft PR as ready for review.
mark_pr_ready() {
  local project_dir="${1:-.}"
  local pr_number="$2"
  local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"

  local repo
  repo="$(get_repo_slug "$project_dir")" || {
    log_msg "$project_dir" "ERROR" \
      "Could not determine repo slug for mark_pr_ready PR #${pr_number}"
    return 1
  }

  _run_with_stderr_capture "$project_dir" timeout "$timeout_gh" gh pr ready "$pr_number" \
    --repo "$repo" || {
    log_msg "$project_dir" "ERROR" \
      "Failed to mark PR #${pr_number} as ready"
    return 1
  }

  log_msg "$project_dir" "INFO" "Marked PR #${pr_number} as ready for review"
}

# --- PR Body Generation ---

# Generate a PR description from the diff using Claude.
# The diff is read from project_dir (the task worktree when the pipeline calls
# this). The model footer reads the coder JSON from coder_project_dir, which
# defaults to project_dir; the pipeline passes the main project dir.
generate_pr_body() {
  local project_dir="${1:-.}"
  local task_number="$2"
  local task_title="${3:-}"
  local coder_project_dir="${4:-$project_dir}"
  local timeout_summary="${AUTOPILOT_TIMEOUT_SUMMARY:-60}"
  local target
  target="$(_resolve_checkout_target "$project_dir")"

  local max_diff_bytes="${AUTOPILOT_MAX_DIFF_BYTES:-500000}"

  local diff_content
  diff_content="$(git -C "$project_dir" diff "${target}...HEAD" 2>/dev/null)"

  if [[ -z "$diff_content" ]]; then
    log_msg "$project_dir" "WARNING" "No diff to generate PR body from"
    echo "Implementation for task ${task_number}."
    return 0
  fi

  # Truncate the diff to avoid E2BIG when passing it as a CLI argument.
  local diff_bytes
  diff_bytes="${#diff_content}"
  if [[ "$diff_bytes" -gt "$max_diff_bytes" ]]; then
    diff_content="${diff_content:0:$max_diff_bytes}
... [truncated at ${max_diff_bytes} bytes]"
    log_msg "$project_dir" "WARNING" \
      "Diff truncated from ${diff_bytes} to ${max_diff_bytes} bytes for PR body generation"
  fi

  local prompt
  prompt="$(_build_pr_body_prompt "$task_number" "$task_title" "$diff_content")"

  local body
  body="$(_run_claude_and_extract "$timeout_summary" "$prompt")" || {
    log_msg "$project_dir" "WARNING" \
      "Claude PR body generation failed, using fallback"
    echo "Implementation for task ${task_number}."
    return 0
  }

  if [[ -z "$body" ]]; then
    echo "Implementation for task ${task_number}."
    return 0
  fi

  body+="$(_build_model_footer "$coder_project_dir" "$task_number")"

  echo "$body"
}

# Include the coder's resolved model in the PR body footer.
# If the resolved model is unavailable, use the configured AUTOPILOT_CLAUDE_MODEL
# alias. If neither is available, omit the footer.
_build_model_footer() {
  local project_dir="$1"
  local task_number="$2"

  local attribution
  attribution="$(build_model_attribution "$project_dir" "coder" "$task_number" "Implemented")"

  if [[ -z "$attribution" ]]; then
    return 0
  fi

  # build_model_attribution reads the effort level from the coder's config
  # directory and includes it next to the model in the footer.
  printf '\n\n---\n%s' "$attribution"
}

# Build the prompt that asks Claude to generate the PR body from a diff.
_build_pr_body_prompt() {
  local task_number="$1"
  local task_title="$2"
  local diff_content="$3"

  cat <<PROMPT
Summarize this git diff as a concise PR description. Include:
- A one-paragraph summary of what changed
- A bulleted list of key changes

Task ${task_number}: ${task_title}

Diff:
${diff_content}
PROMPT
}
