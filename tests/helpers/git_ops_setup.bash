# Shared setup/teardown for git-ops test files.
# Usage: load helpers/git_ops_setup

load helpers/test_template

# Load git-ops.sh and git-pr.sh once per test file so every test inherits their definitions.
source "$BATS_TEST_DIRNAME/../lib/git-ops.sh"
source "$BATS_TEST_DIRNAME/../lib/git-pr.sh"

# Store the specialized git-ops templates here. Each bats run builds them once.
_GITOPS_TEMPLATE_DIR="${BATS_RUN_TMPDIR}/gitops_templates"

# Git user name and email for tests.
readonly _TEST_GIT_EMAIL="test@test.com"
readonly _TEST_GIT_NAME="Test"

setup_file() {
  _create_test_template
  _create_gitops_templates
}

teardown_file() {
  _cleanup_test_template
}

setup() {
  _init_test_from_template

  # Reload the config for each test after the template sets TEST_PROJECT_DIR.
  load_config "$TEST_PROJECT_DIR"

  # Reset the git-ops caches so each test starts without values from previous tests.
  _reset_git_ops_caches

  # Default to direct-checkout mode for existing tests.
  # Worktree-specific tests override this explicitly.
  AUTOPILOT_USE_WORKTREES="false"
}

# Build the specialized Git repository templates for git-ops tests.
_create_gitops_templates() {
  # Skip setup if another test file already created the templates in this run.
  if [[ -f "${_GITOPS_TEMPLATE_DIR}/.ready" ]]; then
    return 0
  fi

  if ! mkdir "${_GITOPS_TEMPLATE_DIR}" 2>/dev/null; then
    # Another test file is creating the templates. Wait for the .ready marker.
    local _wait=0
    while [[ ! -f "${_GITOPS_TEMPLATE_DIR}/.ready" ]]; do
      sleep 0.01
      _wait=$((_wait + 1))
      [[ "$_wait" -lt 500 ]] || return 1
    done
    return 0
  fi

  if ! ( _build_master_template && _build_bare_remote_template && _build_develop_clone_template ); then
    rm -rf "${_GITOPS_TEMPLATE_DIR}"
    echo "ERROR: gitops template creation failed" >&2
    return 1
  fi
  touch "${_GITOPS_TEMPLATE_DIR}/.ready"
}

# Initialize a Git repository with one commit.
_init_repo_with_commit() {
  local dir="$1" branch="$2"
  mkdir -p "$dir"
  git -C "$dir" init -q -b "$branch"
  _configure_git_user "$dir"
  echo "init" > "$dir/README.md"
  git -C "$dir" add -A >/dev/null 2>&1
  git -C "$dir" commit -q -m "Initial commit"
}

# Set the repository's Git user name and email to the test values.
_configure_git_user() {
  git -C "$1" config user.email "$_TEST_GIT_EMAIL"
  git -C "$1" config user.name "$_TEST_GIT_NAME"
}

# The template uses master as the default branch and has no main branch.
_build_master_template() {
  _init_repo_with_commit "${_GITOPS_TEMPLATE_DIR}/master" master
}

# Template: bare remote repo for push tests.
_build_bare_remote_template() {
  local dir="${_GITOPS_TEMPLATE_DIR}/bare"
  mkdir -p "$dir"
  git init --bare "$dir/remote.git" -q
}

# The symbolic-ref test uses a bare remote with a develop branch and a clone of that remote.
_build_develop_clone_template() {
  local base="${_GITOPS_TEMPLATE_DIR}/develop"
  local bare_dir="${base}/bare"
  local clone_dir="${base}/clone"

  mkdir -p "$bare_dir"
  git init --bare "$bare_dir/remote.git" -q

  _init_repo_with_commit "${base}/seed" develop
  git -C "${base}/seed" remote add origin "$bare_dir/remote.git"
  git -C "${base}/seed" push -u origin develop >/dev/null 2>&1
  git -C "$bare_dir/remote.git" symbolic-ref HEAD refs/heads/develop

  git clone -q "$bare_dir/remote.git" "$clone_dir" 2>/dev/null
  _configure_git_user "$clone_dir"
}

