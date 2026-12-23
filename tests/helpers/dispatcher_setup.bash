# Shared setup/teardown for dispatcher test files.
# Provides: setup, teardown, _create_tasks_file, _mock_gh, _mock_claude,
# _mock_timeout, _mock_metrics, _mock_pending_pipeline, _mock_commits_ahead,
# _set_state, _set_task, _get_status, _write_test_gate_result,
# _setup_merge_retry_state, _mock_gh_merge_retry.
# Usage: load helpers/dispatcher_setup

load helpers/test_template

# Load dispatcher.sh once per test file so every test inherits its definitions.
source "$BATS_TEST_DIRNAME/../lib/dispatcher.sh"

setup_file() {
  _create_test_template
}

teardown_file() {
  _cleanup_test_template
}

setup() {
  _init_test_from_template

  load_config "$TEST_PROJECT_DIR"

  # Use direct-checkout mode for existing dispatcher tests.
  AUTOPILOT_USE_WORKTREES="false"

  # Initialize pipeline state for tests.
  init_pipeline "$TEST_PROJECT_DIR"

  # Create a minimal tasks file.
  _create_tasks_file 3

  # Create CLAUDE.md for preflight.
  echo "# Test" > "$TEST_PROJECT_DIR/CLAUDE.md"

  # Mock all external commands as shell functions (faster than script mocks).
  _mock_gh
  _mock_claude
  _mock_timeout
  _mock_ensure_pr_open
}

# --- Shared Helpers ---

# Create a tasks file with N tasks.
_create_tasks_file() {
  local count="${1:-3}"
  local f="${TEST_PROJECT_DIR}/tasks.md"
  local i
  for (( i=1; i<=count; i++ )); do
    printf '## Task %d: Test task %d\nDo thing %d.\n\n' "$i" "$i" "$i" >> "$f"
  done
}

# Mock the gh CLI as a shell function to avoid fork and exec overhead.
_mock_gh() {
  gh() {
    case "$*" in
      *"auth status"*) return 0 ;;
      *"pr view"*"--json state"*) echo "MERGED" ;;
      *"pr view"*"--json url"*) echo "https://github.com/testowner/testrepo/pull/42" ;;
      *"pr view"*) echo "https://github.com/testowner/testrepo/pull/42" ;;
      *"pr diff"*) echo "+added line" ;;
      *"pr create"*) echo "https://github.com/testowner/testrepo/pull/42" ;;
      *"pr merge"*) return 0 ;;
      *"pr ready"*) return 0 ;;
      *"pr comment"*) return 0 ;;
      *"api"*"git/ref"*) echo 'abc123' ;;
      *"api"*"pulls"*"reviews"*) echo "" ;;
      *"api"*"pulls"*"comments"*) echo "" ;;
      *"api"*"issues"*"comments"*) echo "" ;;
      *"api"*) echo '[]' ;;
      *) echo "mock-gh: $*" >&2; return 0 ;;
    esac
  }
  export -f gh
}

# Mock the claude CLI as a shell function to avoid fork and exec overhead.
_mock_claude() {
  claude() {
    echo '{"result":"TITLE: Test PR\nVERDICT: APPROVE","session_id":"sess-123"}'
  }
  export -f claude
}

# Mock _ensure_pr_open so it always reports that the PR is open.
# Override the mock in individual tests of PR state recovery.
_mock_ensure_pr_open() {
  _ensure_pr_open() { return 0; }
  export -f _ensure_pr_open
}

# Restore real _ensure_pr_open from production code (undoes _mock_ensure_pr_open).
# Use in tests that need to verify actual PR state detection behavior.
_restore_real_ensure_pr_open() {
  _ensure_pr_open() {
    local project_dir="$1" pr_number="$2"
    local timeout_gh="${AUTOPILOT_TIMEOUT_GH:-30}"
    local repo
    repo="$(get_repo_slug "$project_dir")" || return 0
    local pr_json
    pr_json="$(timeout "$timeout_gh" gh pr view "$pr_number" \
      --repo "$repo" --json state,isDraft \
      --jq '{state: .state, isDraft: .isDraft}' 2>/dev/null)" || return 0
    local pr_state is_draft
    pr_state="$(echo "$pr_json" | jq -r '.state // empty' 2>/dev/null)" || true
    is_draft="$(echo "$pr_json" | jq -r '.isDraft // false' 2>/dev/null)" || true
    [[ "$pr_state" == "MERGED" ]] && return 1
    if [[ "$pr_state" == "CLOSED" ]]; then
      timeout "$timeout_gh" gh pr reopen "$pr_number" \
        --repo "$repo" 2>/dev/null && return 0 || return 2
    fi
    if [[ "$is_draft" == "true" ]]; then
      _convert_draft_to_ready "$project_dir" "$pr_number" || true
    fi
  }
  export -f _ensure_pr_open
}

# Mock timeout as a shell function to avoid fork and exec overhead.
_mock_timeout() {
  timeout() { shift; "$@"; }
  export -f timeout
}

# Set the pipeline status for a test.
_set_state() {
  local status="$1"
  write_state "$TEST_PROJECT_DIR" "status" "$status"
}

# Set current task number.
_set_task() {
  local num="$1"
  write_state_num "$TEST_PROJECT_DIR" "current_task" "$num"
}

# Read pipeline status.
_get_status() {
  read_state "$TEST_PROJECT_DIR" "status"
}

# Write the given exit code to the test gate result file.
_write_test_gate_result() {
  local code="$1"
  mkdir -p "$TEST_PROJECT_DIR/.autopilot"
  echo "$code" > "$TEST_PROJECT_DIR/.autopilot/test_gate_result"
}

# Create a commit on the current branch for testing pipeline push/PR flow.
_create_test_commit() {
  local msg="${1:-feat: test commit}"
  echo "change-$(date +%s)" >> "$TEST_PROJECT_DIR/testfile.txt"
  git -C "$TEST_PROJECT_DIR" add -A >/dev/null 2>&1
  git -C "$TEST_PROJECT_DIR" commit -m "$msg" -q
}

# Mock the metrics and summary functions used by merged and PR-verification tests.
_mock_metrics() {
  record_task_complete() { return 0; }
  record_phase_durations() { return 0; }
  generate_task_summary_bg() { return 0; }
  should_run_spec_review() { return 1; }
  record_phase_transition() { return 0; }
  export -f record_task_complete record_phase_durations generate_task_summary_bg
  export -f should_run_spec_review record_phase_transition
}

# Mock _count_commits_ahead to report a given number of commits ahead of base.
# Accepts an optional count argument (default: 1).
_mock_commits_ahead() {
  local count="${1:-1}"
  eval "_count_commits_ahead() { echo \"$count\"; }"
  export -f _count_commits_ahead
}

# Mock the full pending-handler pipeline (preflight, coder, push, PR creation).
# Override run_coder after calling this if custom coder behavior is needed.
_mock_pending_pipeline() {
  run_preflight() { return 0; }
  # Use $7 (work_dir) from run_coder's call signature, falling back to $1.
  run_coder() {
    local work_dir="${7:-$1}"
    echo "change" >> "$work_dir/testfile.txt"
    git -C "$work_dir" add -A >/dev/null 2>&1
    git -C "$work_dir" commit -m "feat: implement" -q
    return 0
  }
  push_branch() { return 0; }
  generate_pr_body() { echo "PR body"; }
  create_task_pr() { echo "https://github.com/testowner/testrepo/pull/42"; }
  create_draft_pr() { echo "https://github.com/testowner/testrepo/pull/42"; }
  detect_task_pr() { return 1; }
  # Report that the branch is ahead of the base so the pipeline can create a draft PR.
  _mock_commits_ahead
  run_test_gate_background() { echo "/tmp/test_gate_result"; }
  _trigger_reviewer_background() { return 0; }
  mark_pr_ready() { return 0; }
  export -f run_preflight run_coder push_branch generate_pr_body
  export -f create_task_pr create_draft_pr detect_task_pr
  export -f run_test_gate_background _trigger_reviewer_background mark_pr_ready
}

# Override the gh mock to return the specified PR state for state queries.
# The optional second argument sets isDraft and defaults to false.
_mock_gh_pr_state() {
  export _MOCK_PR_STATE="$1"
  export _MOCK_PR_IS_DRAFT="${2:-false}"
  gh() {
    case "$*" in
      *"auth status"*) return 0 ;;
      *"pr view"*"--json state,isDraft"*) echo "{\"state\":\"$_MOCK_PR_STATE\",\"isDraft\":$_MOCK_PR_IS_DRAFT}" ;;
      *"pr view"*"--json state"*) echo "$_MOCK_PR_STATE" ;;
      *"pr view"*"--json url"*) echo "https://github.com/testowner/testrepo/pull/42" ;;
      *"pr view"*) echo "https://github.com/testowner/testrepo/pull/42" ;;
      *"pr diff"*) echo "+added line" ;;
      *"pr create"*) echo "https://github.com/testowner/testrepo/pull/42" ;;
      *"pr merge"*) return 0 ;;
      *"pr ready"*) return 0 ;;
      *"pr comment"*) return 0 ;;
      *"api"*"git/ref"*) echo 'abc123' ;;
      *"api"*"pulls"*"reviews"*) echo "" ;;
      *"api"*"pulls"*"comments"*) echo "" ;;
      *"api"*"issues"*"comments"*) echo "" ;;
      *"api"*) echo '[]' ;;
      *) echo "mock-gh: $*" >&2; return 0 ;;
    esac
  }
  export -f gh
}

# Simulate a network failure by overriding the gh mock so all gh commands fail.
_mock_gh_failure() {
  gh() { return 1; }
  export -f gh
}

# Set up the shared fixture for tests of the fixing state.
_setup_fixing_state() {
  local fixer_retry_count="${1:-0}"
  _set_state "fixing"
  _set_task 1
  write_state "$TEST_PROJECT_DIR" "pr_number" "42"
  write_state_num "$TEST_PROJECT_DIR" "fixer_retry_count" "$fixer_retry_count"
  AUTOPILOT_MAX_FIXER_RETRIES=1
}

# Write a reviewed.json fixture for a PR. By default, the fixture reports that the review found issues.
_write_reviewed_json() {
  local pr_number="${1:-42}"
  local is_clean="${2:-false}"
  mkdir -p "$TEST_PROJECT_DIR/.autopilot"
  if [[ "$is_clean" == "true" ]]; then
    cat > "$TEST_PROJECT_DIR/.autopilot/reviewed.json" << JSON
{"pr_${pr_number}":{"general":{"sha":"abc","is_clean":true},"dry":{"sha":"abc","is_clean":true}}}
JSON
  else
    cat > "$TEST_PROJECT_DIR/.autopilot/reviewed.json" << JSON
{"pr_${pr_number}":{"general":{"sha":"abc","is_clean":false}}}
JSON
  fi
}

# Set up common merge-retry test fixture with configurable gh mock.
_setup_merge_retry_state() {
  local merge_retry_count="${1:-0}"
  _set_state "merging"
  _set_task 1
  write_state "$TEST_PROJECT_DIR" "pr_number" "42"
  write_state_num "$TEST_PROJECT_DIR" "merge_retry_count" "$merge_retry_count"
  AUTOPILOT_MAX_MERGE_RETRIES=3
  AUTOPILOT_MERGE_RETRY_DELAY=0
  AUTOPILOT_MERGE_WAIT_TIMEOUT=0
  AUTOPILOT_MERGE_POLL_INTERVAL=1
}

# Mock gh for merge retry tests. Tests can set the merge exit code, PR state, mergeable status, and draft status.
_mock_gh_merge_retry() {
  local pr_merge_exit="${1:-1}"
  local pr_state="${2:-OPEN}"
  local mergeable="${3:-MERGEABLE}"
  local is_draft="${4:-false}"
  export _MOCK_MERGE_EXIT="$pr_merge_exit"
  export _MOCK_MERGE_PR_STATE="$pr_state"
  export _MOCK_MERGE_MERGEABLE="$mergeable"
  export _MOCK_MERGE_IS_DRAFT="$is_draft"
  gh() {
    case "$*" in
      *"pr merge"*) return "$_MOCK_MERGE_EXIT" ;;
      *"pr reopen"*) return 0 ;;
      *"pr ready"*) return 0 ;;
      *"pr view"*"--json state,isDraft"*) echo "{\"state\":\"$_MOCK_MERGE_PR_STATE\",\"isDraft\":$_MOCK_MERGE_IS_DRAFT}" ;;
      *"pr view"*"--json state"*--jq*) echo "$_MOCK_MERGE_PR_STATE" ;;
      *"pr view"*"--json state"*) echo "$_MOCK_MERGE_PR_STATE" ;;
      *"pr view"*"--json mergeable"*) echo "{\"mergeable\":\"$_MOCK_MERGE_MERGEABLE\",\"mergeStateStatus\":\"CLEAN\"}" ;;
      *"pr view"*) echo "https://github.com/testowner/testrepo/pull/42" ;;
      *) return 0 ;;
    esac
  }
  export -f gh
}

# Simulate coder output by switching to a task branch and creating a commit.
_setup_coder_commits() {
  local task_number="${1:-1}"
  local branch_name
  branch_name="$(build_branch_name "$task_number")"
  git -C "$TEST_PROJECT_DIR" checkout -b "$branch_name" -q 2>/dev/null || \
    git -C "$TEST_PROJECT_DIR" checkout "$branch_name" -q 2>/dev/null
  _create_test_commit "feat: implement task ${task_number}"
}
