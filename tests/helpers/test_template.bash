# Shared template helper for fast test setup.
# Creates a template git repo and mock scripts once per bats run (shared globally),
# then copies them per test (in setup) instead of recreating from scratch.
#
# Usage in test files:
#   setup_file() { _create_test_template; }
#   teardown_file() { _cleanup_test_template; }
#   setup() { _init_test_from_template; ... }
#
# For read-only tests (no writes to TEST_PROJECT_DIR):
#   setup() { _init_test_readonly; ... }

# Source config.sh at file level so _set_defaults and load_config are available
# in both setup_file() and per-test setup() scopes.
# shellcheck source=../../lib/config.sh
source "${BATS_TEST_DIRNAME}/../lib/config.sh"

# The load_config skip mechanism is built into config.sh itself (checks
# _AUTOPILOT_TEST_SKIP_LOAD). This survives re-sourcing by lib modules
# that source config.sh at file level (e.g., dispatcher.sh, coder.sh).

# Set clean AUTOPILOT defaults at file scope. Bats forks each test from
# file scope, so every test inherits these defaults without per-test cost.
# This removes ~2ms of _unset + _set_defaults overhead per test (~4.4s total).
# SYNC: Keep variable list in sync with _AUTOPILOT_KNOWN_VARS in lib/config.sh.
_unset_autopilot_vars() {
  unset AUTOPILOT_AUTH_FALLBACK AUTOPILOT_BRANCH_PREFIX \
    AUTOPILOT_CLAUDE_CMD AUTOPILOT_CLAUDE_FLAGS AUTOPILOT_CLAUDE_MODEL \
    AUTOPILOT_CLAUDE_EFFORT \
    AUTOPILOT_CLAUDE_OUTPUT_FORMAT AUTOPILOT_CODER_CONFIG_DIR \
    AUTOPILOT_CODER_MODEL AUTOPILOT_FIXER_MODEL AUTOPILOT_MERGER_MODEL \
    AUTOPILOT_REVIEWER_MODEL AUTOPILOT_REVIEWER_MODELS \
    AUTOPILOT_CODEX_MIN_CONFIDENCE AUTOPILOT_CODEX_MODEL \
    AUTOPILOT_CONTEXT_FILES AUTOPILOT_ENV_SNAPSHOT AUTOPILOT_KNOWN_VARS \
    AUTOPILOT_MAX_DIFF_BYTES AUTOPILOT_MAX_LOG_LINES \
    AUTOPILOT_MAX_NETWORK_RETRIES AUTOPILOT_MAX_RETRIES \
    AUTOPILOT_MAX_REVIEWER_RETRIES AUTOPILOT_MAX_SUMMARY_ENTRY_LINES \
    AUTOPILOT_MAX_SUMMARY_LINES AUTOPILOT_MAX_TEST_FIX_RETRIES \
    AUTOPILOT_MAX_TEST_OUTPUT AUTOPILOT_REVIEWERS AUTOPILOT_REVIEWER_ACCOUNT \
    AUTOPILOT_REVIEWER_CONFIG_DIR AUTOPILOT_SELF_UPDATE_INTERVAL \
    AUTOPILOT_SOFT_PAUSE \
    AUTOPILOT_SPEC_REVIEW_CONFIG_DIR AUTOPILOT_SPEC_REVIEW_INTERVAL \
    AUTOPILOT_STALE_LOCK_MINUTES AUTOPILOT_TARGET_BRANCH \
    AUTOPILOT_TASKS_FILE AUTOPILOT_TEST_CMD AUTOPILOT_TEST_JOBS \
    AUTOPILOT_TEST_OUTPUT_TAIL AUTOPILOT_TEST_TIMEOUT \
    AUTOPILOT_TIMEOUT_AUTH_CHECK AUTOPILOT_TIMEOUT_CODER \
    AUTOPILOT_TIMEOUT_CODEX AUTOPILOT_TIMEOUT_DIAGNOSE \
    AUTOPILOT_TIMEOUT_FIXER AUTOPILOT_TIMEOUT_FIX_TESTS \
    AUTOPILOT_TIMEOUT_GH AUTOPILOT_TIMEOUT_MERGER AUTOPILOT_TIMEOUT_MERGE \
    AUTOPILOT_MERGE_MODE \
    AUTOPILOT_TIMEOUT_REVIEWER AUTOPILOT_TIMEOUT_REVIEWER_CLAUDE \
    AUTOPILOT_TIMEOUT_SPEC_REVIEW AUTOPILOT_TIMEOUT_SUMMARY \
    AUTOPILOT_TIMEOUT_TEST_GATE AUTOPILOT_USE_WORKTREES \
    AUTOPILOT_WORKTREE_CLEANUP_INTERVAL AUTOPILOT_WORKTREE_MAX_AGE \
    AUTOPILOT_WORKTREE_SETUP_CMD AUTOPILOT_WORKTREE_SETUP_OPTIONAL \
    AUTOPILOT_FIXER_RESUME_SESSION AUTOPILOT_IDLE_PULL_INTERVAL \
    CLAUDECODE CLAUDE_CONFIG_DIR \
    _AUTOPILOT_CONFIG_LOADED 2>/dev/null || true
}
_unset_autopilot_vars
_set_defaults
_AUTOPILOT_CONFIG_LOADED=1

# Save PATH before any test changes it.
_ORIGINAL_PATH="$PATH"

# All test files in a single Bats run share this template directory.
_GLOBAL_TEMPLATE_DIR="${BATS_RUN_TMPDIR}/global_template"

# The initial state JSON must match the state that init_pipeline() sets in lib/state.sh.
_TEMPLATE_STATE_JSON='{"status":"pending","current_task":1,"retry_count":0,"test_fix_retries":0}'

# Copy using macOS clonefile (fast COW) with fallback to regular copy.
_fast_copy() {
  cp -rc "$1" "$2" 2>/dev/null || cp -r "$1" "$2"
}

# Creates or reuses a shared Git template repository with an initial commit.
_create_test_template() {
  export _TEMPLATE_GIT_DIR="${_GLOBAL_TEMPLATE_DIR}/git"
  export _TEMPLATE_MOCK_DIR="${_GLOBAL_TEMPLATE_DIR}/mocks"
  export _TEMPLATE_NOGIT_DIR="${_GLOBAL_TEMPLATE_DIR}/nogit"

  # Fast path: template already exists from another file in this run.
  if [[ -f "${_GLOBAL_TEMPLATE_DIR}/.ready" ]]; then
    :
  elif mkdir "${_GLOBAL_TEMPLATE_DIR}" 2>/dev/null; then
    # This file's mkdir succeeded first, so it builds the template.
    _build_global_template
    touch "${_GLOBAL_TEMPLATE_DIR}/.ready"
  else
    # Another test file is building the template. Wait up to 5s for the .ready marker.
    local _wait_count=0
    while [[ ! -f "${_GLOBAL_TEMPLATE_DIR}/.ready" ]]; do
      sleep 0.01
      _wait_count=$((_wait_count + 1))
      if [[ "$_wait_count" -ge 500 ]]; then
        echo "ERROR: timed out waiting for test template creation" >&2
        return 1
      fi
    done
  fi

  # Set config defaults in setup_file scope so forked test processes inherit them.
  _set_defaults
  _AUTOPILOT_CONFIG_LOADED=1

}

# Builds the global template once per Bats run.
_build_global_template() {
  mkdir -p "$_TEMPLATE_GIT_DIR"
  git -C "$_TEMPLATE_GIT_DIR" init -q -b main
  git -C "$_TEMPLATE_GIT_DIR" config user.email "test@test.com"
  git -C "$_TEMPLATE_GIT_DIR" config user.name "Test"
  echo "initial" > "$_TEMPLATE_GIT_DIR/README.md"
  git -C "$_TEMPLATE_GIT_DIR" add -A >/dev/null 2>&1
  git -C "$_TEMPLATE_GIT_DIR" commit -m "init" -q
  git -C "$_TEMPLATE_GIT_DIR" remote add origin \
    "https://github.com/testowner/testrepo.git" 2>/dev/null || true

  # Remove unnecessary .git files and directories to reduce cp -r I/O per test.
  rm -rf "$_TEMPLATE_GIT_DIR/.git/hooks" \
         "$_TEMPLATE_GIT_DIR/.git/description" \
         "$_TEMPLATE_GIT_DIR/.git/info" \
         "$_TEMPLATE_GIT_DIR/.git/COMMIT_EDITMSG" \
         "$_TEMPLATE_GIT_DIR/.git/logs" \
         "$_TEMPLATE_GIT_DIR/.git/objects/info" \
         "$_TEMPLATE_GIT_DIR/.git/objects/pack" \
         "$_TEMPLATE_GIT_DIR/.git/refs/tags"

  # Create the .autopilot state directory in the template.
  mkdir -p "$_TEMPLATE_GIT_DIR/.autopilot/logs" \
           "$_TEMPLATE_GIT_DIR/.autopilot/locks"
  echo "$_TEMPLATE_STATE_JSON" > "$_TEMPLATE_GIT_DIR/.autopilot/state.json"

  # Build a smaller template without .git for tests that don't need Git.
  export _TEMPLATE_NOGIT_DIR="${_GLOBAL_TEMPLATE_DIR}/nogit"
  mkdir -p "$_TEMPLATE_NOGIT_DIR/.autopilot/logs" \
           "$_TEMPLATE_NOGIT_DIR/.autopilot/locks"
  echo "$_TEMPLATE_STATE_JSON" > "$_TEMPLATE_NOGIT_DIR/.autopilot/state.json"
  echo "initial" > "$_TEMPLATE_NOGIT_DIR/README.md"

  # Build template mock scripts.
  mkdir -p "$_TEMPLATE_MOCK_DIR"
  _create_template_mocks
}

# This function does nothing because Bats removes the global template after the run.
_cleanup_test_template() {
  :
}

# All init modes create a directory for mock commands and prepend the mock
# directories to PATH. Each test subprocess inherits the AUTOPILOT defaults
# set once at file scope when Bats loads the file.
_init_test_env() {
  TEST_MOCK_BIN="$BATS_TEST_TMPDIR/mocks"
  mkdir "$TEST_MOCK_BIN"
  _AUTOPILOT_TEST_SKIP_LOAD=1
  PATH="$_ORIGINAL_PATH"
  export PATH="${TEST_MOCK_BIN}:${_TEMPLATE_MOCK_DIR}:${PATH}"
}

# Copies src_dir to the test's project directory and sets up the test environment.
_init_test_from_template_base() {
  local src_dir="$1"
  TEST_PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  _fast_copy "$src_dir" "$TEST_PROJECT_DIR"
  _init_test_env
}

# Copies lightweight no-git template to per-test directory.
# Use this for tests that don't need git operations (faster, less I/O).
# Includes a default get_repo_slug mock; override per-test if needed.
_init_test_from_template_nogit() {
  _init_test_from_template_base "$_TEMPLATE_NOGIT_DIR"
  # The default get_repo_slug mock works without a .git/ directory.
  get_repo_slug() { echo "testowner/testrepo"; }
  export -f get_repo_slug

  # Empty gh responses leave mergeability unknown. Record the waits so tests run every
  # retry without spending the full timeout. Preserve existing mocks and other callers.
  if declare -F _poll_mergeability >/dev/null && ! declare -F sleep >/dev/null; then
    # _poll_mergeability calls this mock and tracks time by adding the delays.
    # shellcheck disable=SC2329
    sleep() {
      if [[ "${FUNCNAME[1]:-}" == _poll_mergeability ]]; then
        printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/merge-poll-sleeps"
      else
        command sleep "$@"
      fi
    }
  fi
}

# Copies the Git template repository to the test's project directory.
_init_test_from_template() {
  _init_test_from_template_base "$_TEMPLATE_GIT_DIR"
}

# Points TEST_PROJECT_DIR at the shared template without copying.
# Near-zero per-test I/O (only creates a mock bin directory).
# For tests that only read config, check constants, or call pure functions.
# Tests MUST NOT write to TEST_PROJECT_DIR.
_init_test_readonly() {
  TEST_PROJECT_DIR="$_TEMPLATE_NOGIT_DIR"
  _init_test_env
  # The default get_repo_slug mock works without a .git/ directory.
  get_repo_slug() { echo "testowner/testrepo"; }
  export -f get_repo_slug
}

# Copies .git from the Git template to an existing nogit test directory.
# Call this after _init_test_from_template_nogit if the test needs Git operations.
_add_git_to_test_dir() {
  _fast_copy "$_TEMPLATE_GIT_DIR/.git" "$TEST_PROJECT_DIR/.git"
}

# Trigger log rotation immediately (bypasses throttle in log_msg).
flush_log_rotation() {
  _rotate_log "$1"
}

# Creates standard mock scripts in the template mock directory.
_create_template_mocks() {
  # Mock gh CLI.
  cat > "${_TEMPLATE_MOCK_DIR}/gh" << 'MOCK'
#!/usr/bin/env bash
case "$*" in
  *"auth status"*) exit 0 ;;
  *"pr view"*"--json state"*) echo "MERGED" ;;
  *"pr view"*"--json url"*) echo "https://github.com/testowner/testrepo/pull/42" ;;
  *"pr view"*"headRefOid"*) echo "abc123def456" ;;
  *"pr view"*"headRefName"*) echo "autopilot/task-1" ;;
  *"pr view"*) echo "https://github.com/testowner/testrepo/pull/42" ;;
  *"pr diff"*) echo "+added line" ;;
  *"pr create"*) echo "https://github.com/testowner/testrepo/pull/42" ;;
  *"pr merge"*) exit 0 ;;
  *"pr comment"*) exit 0 ;;
  *"api"*"git/ref"*) echo 'abc123' ;;
  *"api"*"pulls"*"reviews"*) echo "" ;;
  *"api"*"pulls"*"comments"*) echo "" ;;
  *"api"*"issues"*"comments"*) echo "" ;;
  *"api"*) echo '[]' ;;
  *) echo "mock-gh: $*" >&2; exit 0 ;;
esac
MOCK
  chmod +x "${_TEMPLATE_MOCK_DIR}/gh"

  # Mock claude CLI.
  cat > "${_TEMPLATE_MOCK_DIR}/claude" << 'MOCK'
#!/usr/bin/env bash
echo '{"result":"NO_ISSUES_FOUND","session_id":"sess-123"}'
MOCK
  chmod +x "${_TEMPLATE_MOCK_DIR}/claude"

  # The timeout mock ignores the time limit and runs the command directly.
  cat > "${_TEMPLATE_MOCK_DIR}/timeout" << 'MOCK'
#!/usr/bin/env bash
shift  # skip timeout value
exec "$@"
MOCK
  chmod +x "${_TEMPLATE_MOCK_DIR}/timeout"
}
