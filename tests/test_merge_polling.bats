#!/usr/bin/env bats
# Check mergeability polling with the same no-Git fixture as the merger tests.

load helpers/test_template
source "$BATS_TEST_DIRNAME/../lib/merge-pr.sh"

# Build the shared template once.
setup_file() {
  _create_test_template
}

# Run the real status parser and record every GitHub query.
setup() {
  _init_test_from_template_nogit
  unset AUTOPILOT_MERGE_WAIT_TIMEOUT AUTOPILOT_MERGE_POLL_INTERVAL

  # Keep a missing clock stub from making the regression tests wait on the clock.
  cat > "$TEST_MOCK_BIN/sleep" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/external-sleeps"
SH
  chmod +x "$TEST_MOCK_BIN/sleep"

  # check_pr_mergeable runs both mocks through the shell.
  # shellcheck disable=SC2329
  timeout() { shift; "$@"; }
  # Report UNKNOWN until the specified query, then report CLEAN.
  # shellcheck disable=SC2329
  gh() {
    printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/queries"
    if [ "$(wc -l < "$BATS_TEST_TMPDIR/queries")" -ge "$clean_on_query" ]; then
      echo '{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN"}'
    else
      echo '{"mergeable":"UNKNOWN","mergeStateStatus":"UNKNOWN"}'
    fi
  }
}

@test "a clean PR needs one query and no delay" {
  local clean_on_query=1
  _poll_mergeability "$TEST_PROJECT_DIR" 42

  [ "$(wc -l < "$BATS_TEST_TMPDIR/queries")" -eq 1 ]
  [ ! -e "$BATS_TEST_TMPDIR/merge-poll-sleeps" ]
  [ ! -e "$BATS_TEST_TMPDIR/external-sleeps" ]
}

@test "polling stops on the first clean response at the configured interval" {
  local clean_on_query=3
  AUTOPILOT_MERGE_POLL_INTERVAL=7 _poll_mergeability "$TEST_PROJECT_DIR" 42

  [ "$(wc -l < "$BATS_TEST_TMPDIR/queries")" -eq 3 ]
  [ ! -e "$BATS_TEST_TMPDIR/external-sleeps" ]
  [ "$(cat "$BATS_TEST_TMPDIR/merge-poll-sleeps")" = $'7\n7' ]
}

@test "an unknown PR gets six five-second retries by default" {
  local clean_on_query=8
  _poll_mergeability "$TEST_PROJECT_DIR" 42

  [ "$(wc -l < "$BATS_TEST_TMPDIR/queries")" -eq 7 ]
  [ ! -e "$BATS_TEST_TMPDIR/external-sleeps" ]
  [ "$(cat "$BATS_TEST_TMPDIR/merge-poll-sleeps")" = $'5\n5\n5\n5\n5\n5' ]
}

@test "other callers still reach the sleep command" {
  sleep 0

  [ "$(cat "$BATS_TEST_TMPDIR/external-sleeps")" = 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/merge-poll-sleeps" ]
}
