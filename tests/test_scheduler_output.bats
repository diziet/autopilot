#!/usr/bin/env bats
# Scheduler checks must recognise an early match even when the rest exceeds the pipe buffer.

load helpers/mock_setup

setup_file() {
  _create_mock_template
}

teardown_file() {
  _cleanup_mock_template
}

setup() {
  _setup_isolated_env
  _setup_valid_project "$TEST_DIR/project"
}

teardown() {
  _teardown_isolated_env
}

@test "doctor finds the project on the first line of a large crontab" {
  _mock_uname Linux
  cat > "$MOCK_BIN/crontab" << 'MOCK'
#!/usr/bin/env bash
echo "* * * * * $PWD/bin/autopilot-dispatch"
awk 'BEGIN { for (i = 0; i < 4096; i++) printf "# %0128d\n", i }'
MOCK
  chmod +x "$MOCK_BIN/crontab"

  PATH="$MOCK_BIN:$UTILS_BIN" run "$BATS_TEST_DIRNAME/../bin/autopilot-doctor" "$TEST_DIR/project"
  [[ "$output" == *"[PASS] Scheduler active — crontab entries"* ]]
}

@test "start offers installation when the scheduler failure precedes a long report" {
  cat > "$MOCK_BIN/autopilot-doctor" << 'MOCK'
#!/usr/bin/env bash
printf '\033[31m[FAIL]\033[0m No scheduler found\n'
awk 'BEGIN { for (i = 0; i < 4096; i++) printf "# %0128d\n", i }'
exit 1
MOCK
  chmod +x "$MOCK_BIN/autopilot-doctor"

  local exit_code=0
  PATH="$MOCK_BIN:$UTILS_BIN" "$BATS_TEST_DIRNAME/../bin/autopilot-start" "$TEST_DIR/project" \
    </dev/null >"$TEST_DIR/report" || exit_code=$?
  [ "$exit_code" -eq 1 ]
  grep -Fxq "Run: autopilot-schedule $TEST_DIR/project" "$TEST_DIR/report"
}
