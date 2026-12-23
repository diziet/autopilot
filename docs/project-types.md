# Supported Project Types

Reference for auto-detected test and lint frameworks, manual configuration for unsupported languages, and test output parsing.

## Auto-Detected Test Frameworks

When `AUTOPILOT_TEST_CMD` is empty (the default), Autopilot checks the project directory in this order and uses the **first match**:

| Priority | Framework | Detection Logic | Command Run |
|----------|-----------|-----------------|-------------|
| 1 | **pytest** | `conftest.py` or `tests/conftest.py` exists; or `pyproject.toml` contains "pytest"; or any `requirements*.txt` contains "pytest" | `pytest -p no:cov` |
| 2 | **npm test** | `package.json` exists with a non-empty `scripts.test` field | `npm test` |
| 3 | **bats** | Any `*.bats` file exists in `tests/` | `bats tests/` |
| 4 | **Cargo** | `Cargo.toml` exists | `cargo test` |
| 5 | **Go** | `go.mod` exists | `go test ./...` |
| 6 | **RSpec** | `Gemfile` exists and contains "rspec" | `bundle exec rspec` |
| 7 | **Rake** | `Gemfile` and `Rakefile` exist | `bundle exec rake test` |
| 8 | **Gradle** | `gradlew` script exists | `./gradlew test` |
| 9 | **Maven** | `pom.xml` exists | `mvn test` |
| 10 | **make test** | `Makefile` exists with a `test:` target | `make test` |

**Autopilot stops checking after the first match.** If a project has both `conftest.py` and a `package.json` with a test script, Autopilot runs only pytest.

**Coverage disabled.** When Autopilot detects pytest, it runs pytest with `-p no:cov` to avoid the coverage plugin's overhead during pipeline runs. To collect coverage, set `AUTOPILOT_TEST_CMD` yourself.

If none of the checks match, the test gate reports "no test command detected" and the pipeline continues without running tests.

---

## Auto-Detected Lint Commands

Autopilot checks for project files in this order to identify the lint tool:

| Priority | Tool | Detection Logic | Command Run |
|----------|------|-----------------|-------------|
| 1 | **ruff** | `ruff.toml`, `.ruff.toml`, or `pyproject.toml` with `[tool.ruff]` | `ruff check .` |
| 2 | **flake8** | `.flake8`, `setup.cfg` with `[flake8]`, or `tox.ini` with `[flake8]` | `flake8` |
| 3 | **ESLint** | `.eslintrc.*` config file, or `package.json` with `eslintConfig` | `npx eslint .` |
| 4 | **Cargo clippy** | `Cargo.toml` exists | `cargo clippy` |
| 5 | **golangci-lint** | `.golangci.yml` or `.golangci.yaml` exists | `golangci-lint run` |
| 6 | **RuboCop** | `.rubocop.yml` exists | `bundle exec rubocop` |
| 7 | **make lint** | `Makefile` exists with a `lint:` target | `make lint` |

If none of the checks match, the lint hook is a **no-op**. It runs `true`, which succeeds silently without linting any files.

There is no `AUTOPILOT_LINT_CMD` config variable. To use a custom lint command, add a `lint:` target to your Makefile. Autopilot checks for this target at priority 7.

```makefile
lint:
	npx eslint src/
	# or: ruff check .
	# or: cargo clippy
```

---

## Manual Configuration for Unsupported Languages

If Autopilot does not detect your language or framework, set `AUTOPILOT_TEST_CMD` in `autopilot.conf`.

| Language | Framework | Example `AUTOPILOT_TEST_CMD` |
|----------|-----------|------------------------------|
| Ruby | RSpec | `bundle exec rspec` |
| Rust | Cargo | `cargo test` |
| Go | go test | `go test ./...` |
| Java | Gradle | `./gradlew test` |
| Java | Maven | `mvn test` |
| JavaScript | Jest | `npx jest` |
| JavaScript | Vitest | `npx vitest run` |
| Python | unittest | `python -m unittest discover` |
| Elixir | ExUnit | `mix test` |

### Configuration Examples

**Rust project:**

```bash
# autopilot.conf
AUTOPILOT_TEST_CMD="cargo test"
```

**Go project:**

```bash
# autopilot.conf
AUTOPILOT_TEST_CMD="go test ./..."
```

**Ruby/RSpec project:**

```bash
# autopilot.conf
AUTOPILOT_TEST_CMD="bundle exec rspec"
```

**Java/Gradle project:**

```bash
# autopilot.conf
AUTOPILOT_TEST_CMD="./gradlew test"
```

**Combined lint and test:**

```bash
# autopilot.conf
AUTOPILOT_TEST_CMD="npm run lint && npx jest"
```

When `AUTOPILOT_TEST_CMD` is set, Autopilot skips auto-detection.

---

## Test Output Parsing

Autopilot parses test output into summaries (pass and fail counts, duration) for PR comments and metrics. It recognizes seven output formats:

### Recognized Formats

| Format | Framework | What's Parsed |
|--------|-----------|---------------|
| **TAP** (Test Anything Protocol) | bats | Lines starting with `ok <N>` and `not ok <N>` |
| **pytest summary** | pytest | The `=== N passed, M failed in X.XXs ===` summary line |
| **Jest/Vitest** | Jest, Vitest | `Tests: N passed, M failed` and `Time:` lines |
| **RSpec** | RSpec | `N examples, M failures` summary line |
| **Go test** | go test | `ok`/`FAIL` lines with package paths and `--- FAIL` lines |
| **Cargo test** | Rust | `test result: ok/FAILED. N passed; M failed` summary |
| **JUnit/Maven** | Gradle, Maven | `Tests run: N, Failures: M, Errors: E` summary |

**TAP parsing** counts `ok` lines as passes and `not ok` lines as failures. It works with any tool that writes TAP, including bats.

**pytest parsing** extracts passed, failed, and error counts from the summary line. Autopilot counts errors as failures.

**Framework detection:** When Autopilot detects the test command automatically, it selects the parser by command name (e.g., `cargo test` → Cargo parser). For a custom `AUTOPILOT_TEST_CMD`, it tries each parser in turn and uses the first that matches.

### Unrecognized Formats

If Autopilot does not recognize the test output format, it:

- Determines **pass vs. fail** from the command's exit code (0 = pass, non-zero = fail)
- Includes the last lines of raw test output in PR comments. `AUTOPILOT_TEST_OUTPUT_TAIL` sets the number of lines (default: 80 lines)
- Shows `"Tests: completed (no structured output detected)"` instead of pass/fail counts
- Includes up to `AUTOPILOT_MAX_TEST_OUTPUT` lines of test output in fixer prompts (default: 500) so the fixer can see what failed

### Timeout Detection

If a test command exceeds its timeout, Autopilot reports the timeout regardless of output format. The summary shows `0 passed, 0 failed` with a timeout indicator.

---

## Related Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_TEST_CMD` | `""` (auto-detect) | Custom test command — bypasses auto-detection |
| `AUTOPILOT_TEST_TIMEOUT` | `300` | Timeout for test command in coder Stop hooks |
| `AUTOPILOT_TIMEOUT_TEST_GATE` | `300` | Timeout for the full test gate pipeline phase |
| `AUTOPILOT_TEST_OUTPUT_TAIL` | `80` | Lines of test output in PR comments |
| `AUTOPILOT_MAX_TEST_OUTPUT` | `500` | Lines of test output in fixer/test-fixer prompts |

`AUTOPILOT_TEST_TIMEOUT` and `AUTOPILOT_TIMEOUT_TEST_GATE` limit different steps. `TEST_TIMEOUT` limits the test command in the coder's Stop hooks, which run often during editing. `TIMEOUT_TEST_GATE` limits the entire test gate phase, including setup, test execution, and result parsing. When both limits use the default of 300s, the gate timeout takes precedence. If setup and parsing cause the gate to exceed its limit, the per-test timeout message may not appear. To get the per-test timeout message, set `TIMEOUT_TEST_GATE` higher than `TEST_TIMEOUT`.

See [Configuration Reference](configuration.md) for the full list of variables.
