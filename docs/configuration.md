# Configuration Reference

Reference for all Autopilot configuration variables, account setup, custom reviewers, and the permission model.

## Config Files

Autopilot reads configuration from two files in the project directory:

| File | Purpose |
|------|---------|
| `autopilot.conf` | Project-level config (commit to repo) |
| `.autopilot/config.conf` | Local overrides (gitignored) |

Both files use plain `KEY=VALUE` syntax. Autopilot accepts only lines that match `AUTOPILOT_[A-Z_]+=`. Comments start with `#`. Autopilot ignores blank lines.

```bash
# Example autopilot.conf
AUTOPILOT_CLAUDE_FLAGS="--dangerously-skip-permissions"
AUTOPILOT_TIMEOUT_CODER=3600
AUTOPILOT_REVIEWERS="general,security"
```

### Security

Autopilot **parses config files line by line and never sources them**, so a config file in a cloned repository cannot run arbitrary code. Autopilot ignores unknown variable names without a warning.

### Precedence

When multiple sources set the same variable, Autopilot uses the value from the highest-priority source.

```
environment variable  >  .autopilot/config.conf  >  autopilot.conf  >  built-in default
```

An environment variable overrides any setting for a single run:

```bash
AUTOPILOT_TIMEOUT_CODER=1800 autopilot-dispatch /path/to/project
```

### Value Syntax

- Unquoted: `AUTOPILOT_TIMEOUT_CODER=2700`
- Double-quoted: `AUTOPILOT_CLAUDE_FLAGS="--dangerously-skip-permissions"`
- Single-quoted: `AUTOPILOT_CLAUDE_CMD='claude'`

Autopilot removes surrounding single or double quotes and preserves special characters inside them.

---

## All Variables

### Claude Code Settings

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_CLAUDE_CMD` | `claude` | Claude CLI binary name or absolute path (see note below) |
| `AUTOPILOT_CLAUDE_FLAGS` | `""` (empty) | Extra flags passed to every Claude invocation |
| `AUTOPILOT_CLAUDE_MODEL` | `claude-opus-5-5` | Claude model to use (passed via `--model` flag) |
| `AUTOPILOT_CLAUDE_EFFORT` | `""` (empty) | Reasoning effort (passed via `--effort` flag). One of `low`, `medium`, `high`, `xhigh`, `max`. Empty defers to the account's `settings.json` `effortLevel` |
| `AUTOPILOT_CLAUDE_OUTPUT_FORMAT` | `json` | Output format for Claude responses |
| `AUTOPILOT_CODER_CONFIG_DIR` | `""` (empty) | `CLAUDE_CONFIG_DIR` for coder/fixer/test-fixer agents |
| `AUTOPILOT_REVIEWER_CONFIG_DIR` | `""` (empty) | `CLAUDE_CONFIG_DIR` for reviewer and merger agents |
| `AUTOPILOT_SPEC_REVIEW_CONFIG_DIR` | `""` (empty) | `CLAUDE_CONFIG_DIR` for spec review agent (falls back to `AUTOPILOT_CODER_CONFIG_DIR`) |

> **launchd PATH note:** macOS launchd agents do not inherit your shell `PATH` from `~/.zshrc`. If `claude` is installed outside the standard system directories (e.g., `~/.local/bin/`), the launchd job cannot find it and exits with code 127. To fix this, set `AUTOPILOT_CLAUDE_CMD` to an absolute path:
>
> ```bash
> AUTOPILOT_CLAUDE_CMD="/Users/you/.local/bin/claude"
> ```
>
> Or re-run `autopilot-schedule`. It detects where `claude` is installed and adds that directory to the plist `PATH`.

### Task Source

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_TASKS_FILE` | `""` (auto-detect) | Path to the tasks file relative to project root |
| `AUTOPILOT_CONTEXT_FILES` | `""` (none) | Colon-separated paths to reference documents |

### Timeouts (seconds)

| Variable | Default | Human | Description |
|----------|---------|-------|-------------|
| `AUTOPILOT_TIMEOUT_CODER` | `2700` | 45 min | Coder agent implementation time |
| `AUTOPILOT_TIMEOUT_FIXER` | `900` | 15 min | Fixer agent review feedback time |
| `AUTOPILOT_TIMEOUT_TEST_GATE` | `300` | 5 min | Test gate execution |
| `AUTOPILOT_TIMEOUT_REVIEWER` | `600` | 10 min | Full review cycle (all reviewers) |
| `AUTOPILOT_TIMEOUT_REVIEWER_CLAUDE` | `450` | 7.5 min | Per-reviewer Claude call (must be < `TIMEOUT_REVIEWER`) |
| `AUTOPILOT_TIMEOUT_MERGER` | `600` | 10 min | Merger agent's final review |
| `AUTOPILOT_TIMEOUT_MERGE` | `1800` | 30 min | One `make merge pr=N` run, including the wait for the target repo's gate lock (see [Merging](#merging)) |
| `AUTOPILOT_TIMEOUT_SUMMARY` | `60` | 1 min | Background task summary generation |
| `AUTOPILOT_TIMEOUT_DIAGNOSE` | `300` | 5 min | Failure diagnosis agent |
| `AUTOPILOT_TIMEOUT_SPEC_REVIEW` | `1200` | 20 min | Spec compliance review (runs asynchronously) |
| `AUTOPILOT_TIMEOUT_FIX_TESTS` | `600` | 10 min | Test fixer agent |
| `AUTOPILOT_TIMEOUT_GH` | `30` | 30 sec | GitHub API calls via `gh` CLI |

**Timeout nesting:** `AUTOPILOT_TIMEOUT_REVIEWER_CLAUDE` must be less than `AUTOPILOT_TIMEOUT_REVIEWER`. The outer timeout covers the full review cycle: fetching the diff, posting comments, and all reviewer calls. The inner timeout applies to each reviewer separately.

### Limits

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_MAX_RETRIES` | `5` | Max coder respawns per task before diagnosis |
| `AUTOPILOT_MAX_TEST_FIX_RETRIES` | `3` | Max test fixer attempts before escalating |
| `AUTOPILOT_STALE_LOCK_MINUTES` | *(derived)* | Treat lock files older than this many minutes as stale and remove them. When empty, the value is the longest configured agent timeout in minutes plus 5 minutes. The merger review and `make merge` run in one dispatcher tick, so `AUTOPILOT_TIMEOUT_MERGER` plus `AUTOPILOT_TIMEOUT_MERGE` counts as one timeout. With the default `AUTOPILOT_TIMEOUT_CODER=2700` (45 min), that is 50 minutes. Set a value to override it. |
| `AUTOPILOT_MAX_LOG_LINES` | `50000` | Rotate `pipeline.log` after this many lines |
| `AUTOPILOT_MAX_DIFF_BYTES` | `500000` | For a larger diff, run only the diff-reduction reviewer, on the changed-file list and the first <!-- fact:diff-sample-bytes -->200,000<!-- /fact --> bytes of the diff |
| `AUTOPILOT_MAX_SUMMARY_LINES` | `50` | Max lines of completed-task summary in coder context |
| `AUTOPILOT_MAX_SUMMARY_ENTRY_LINES` | `20` | Max lines per individual summary entry |
| `AUTOPILOT_FIXER_RETRY_DELAY` | `30` | Delay in seconds before retrying after an empty fixer output |

### Testing

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_TEST_CMD` | `""` (auto-detect) | Custom test command (bypasses auto-detection) |
| `AUTOPILOT_TEST_JOBS` | `20` | Number of parallel jobs for bats test execution |
| `AUTOPILOT_TEST_TIMEOUT` | `300` | Timeout for the test command when run inside coder Stop hooks |
| `AUTOPILOT_TEST_OUTPUT_TAIL` | `80` | Lines of test output included in PR comments |
| `AUTOPILOT_MAX_TEST_OUTPUT` | `500` | Max lines of test output included in fixer/test-fixer prompts |

**Two test timeouts cover different scopes:**

- **`AUTOPILOT_TIMEOUT_TEST_GATE`** (Timeouts section above) limits the entire test gate phase, including setup, test execution and result parsing. It is the outer timeout when the dispatcher runs the test gate as a pipeline step.
- **`AUTOPILOT_TEST_TIMEOUT`** limits how long the test command can run in the coder's Stop hooks. The hooks run lint and tests after every edit. This timeout is usually shorter because the hooks run often and should not block the agent for long.

**`AUTOPILOT_MAX_TEST_OUTPUT`** sets how many lines of test output go into the fixer and test fixer prompts when tests fail. When the test gate fails, the full output is saved to `.autopilot/logs/test-output-task-N.txt`. The fixer gets this output, truncated to that limit, so it can see which tests failed and why.

`AUTOPILOT_MAX_TEST_OUTPUT` limits test output in the fixer prompt to 500 lines by default. `AUTOPILOT_TEST_OUTPUT_TAIL` limits the tail of the output in the PR comment to 80 lines by default. The higher default gives the fixer more context for debugging. If you lower `MAX_TEST_OUTPUT` below `TEST_OUTPUT_TAIL`, the fixer sees less test output than the PR comment shows.

When `AUTOPILOT_TEST_CMD` is empty, Autopilot auto-detects the test framework. See [Test Command](#test-command) below for detection details.

### Review

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_REVIEWERS` | `general,dry,performance,security,design` | Comma-separated reviewer personas |
| `AUTOPILOT_REVIEWER_INTERACTIVE` | `false` | Run reviewers in interactive mode with full tool access (see [Interactive Reviewer Mode](#interactive-reviewer-mode)) |
| `AUTOPILOT_TIMEOUT_REVIEWER_INTERACTIVE` | `300` | Timeout for interactive reviewer calls (5 min) |
| `AUTOPILOT_SPEC_REVIEW_INTERVAL` | `5` | Run spec compliance every Nth merged task (0 = disable) |
| `AUTOPILOT_CODEX_MODEL` | `o4-mini` | Codex model to use (requires `codex` in reviewer list) |
| `AUTOPILOT_CODEX_MIN_CONFIDENCE` | `0.7` | Minimum confidence score (0.0–1.0) for posting Codex findings |
| `AUTOPILOT_TIMEOUT_CODEX` | `450` | Timeout in seconds for the Codex review call |

### Branches

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_BRANCH_PREFIX` | `autopilot` | Branch naming prefix (`<prefix>/task-N`) |
| `AUTOPILOT_TARGET_BRANCH` | `""` (auto-detect) | Base branch for PRs (empty = detect via `gh repo view`) |

### Merging

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_MERGE_MODE` | `auto` | How an approved PR is merged: `auto`, `make-merge` or `squash`. Any other value, including an empty one, stops `load_config` with a CRITICAL message |

- **`auto`** runs `make merge pr=N` in the task worktree when its `Makefile` has a `merge` rule whose recipe runs `scripts/merge.py`, and squash-merges otherwise.
- **`make-merge`** always runs `make merge pr=N` in the task worktree.
- **`squash`** always runs `gh pr merge --squash --delete-branch`.

`make merge` runs the target repository's gate on a preview merge of the PR and merges with a merge commit. When that gate fails, the PR goes back to the fixer with the gate output. [architecture.md — Merging](architecture.md#merging) describes each outcome.

### Worktrees

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_USE_WORKTREES` | `true` | Use git worktrees for task branches instead of direct checkout |
| `AUTOPILOT_WORKTREE_SETUP_CMD` | `""` (none) | Custom shell command to run in worktree after creation (e.g., `make setup`) |
| `AUTOPILOT_WORKTREE_SETUP_OPTIONAL` | `false` | If `true`, continue even when worktree dependency install fails |

When `AUTOPILOT_USE_WORKTREES` is `true` (the default), each task gets its own git worktree at `.autopilot/worktrees/task-N/`. Autopilot never changes the user's working tree, so:

- You can continue working in your repo while Autopilot runs
- Multiple agents can work on different tasks simultaneously
- A coder crash cannot leave uncommitted changes in your working tree

Set it to `false` for projects with relative symlinks that escape the repo root, submodules with relative paths, or other setups that git worktrees do not support.

```bash
# Disable worktrees for worktree-incompatible projects
AUTOPILOT_USE_WORKTREES="false"
```

#### Known Limitation: Relative Symlinks

Relative symlinks that point outside the repository (e.g., `data -> ../../shared-data`) break in Autopilot worktrees. The worktrees are at `.autopilot/worktrees/task-N/`, deeper than the project root, so those relative paths resolve to the wrong location.

Autopilot checks for these symlinks at three points:

1. **`autopilot init`** — scans tracked files for escaping symlinks and sets `AUTOPILOT_USE_WORKTREES=false` in the generated `autopilot.conf`.
2. **`autopilot doctor`** prints a `[WARN]` advising you to disable worktrees if it finds symlinks that point outside the repo root.
3. **Runtime (`create_task_branch`)** — scans before creating each worktree. If it finds an escaping symlink (e.g., one a developer added after init), it uses direct checkout mode for that task.

The scan uses `git ls-files -s` to find tracked symlinks (mode `120000`), then checks whether each target resolves outside the repo root. The scan does not report a symlink whose target is inside the repo root. A worktree has the same tracked files at the same relative paths, so a relative target inside the repo resolves to the worktree's copy.

#### Worktree Dependency Installation

After creating a worktree, Autopilot detects and installs the project's dependencies with `lib/worktree-deps.sh`:

| Ecosystem | Detection | Command |
|-----------|-----------|---------|
| Node.js | `package.json` | `npm install` / `yarn install` / `pnpm install` (based on lockfile) |
| Python | `requirements.txt` or `pyproject.toml` | `make setup` when the `Makefile` has a `setup` rule; otherwise `python3 -m venv .venv && pip install -r requirements.txt` |
| Ruby | `Gemfile` | `bundle install` |
| Go | `go.mod` | `go mod download` |

If a Python project's `Makefile` has a `setup` rule, Autopilot runs `make -C <worktree> setup` instead of the venv commands. The project's recipe chooses the Python interpreter. Autopilot uses the exit code of `make setup` to determine whether installation failed. It reads the `Makefile` text to find the rule without running `make`.

If several ecosystems are detected, all of them are installed. After that, `AUTOPILOT_WORKTREE_SETUP_CMD` runs if it is set. Use it for custom build steps:

```bash
# Run a custom build step after dependency installation
AUTOPILOT_WORKTREE_SETUP_CMD="make setup"
```

If any install step fails, the task fails by default. Set `AUTOPILOT_WORKTREE_SETUP_OPTIONAL=true` to log the failure as a warning and continue:

```bash
# Don't block the pipeline if optional dependencies fail
AUTOPILOT_WORKTREE_SETUP_OPTIONAL="true"
```

### Network and Auth

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_MAX_NETWORK_RETRIES` | <!-- fact:max-network-retries -->100<!-- /fact --> | Max retries for transient network errors before failing |
| `AUTOPILOT_MAX_REVIEWER_RETRIES` | `5` | Max retries for reviewer agent failures |
| `AUTOPILOT_AUTH_FALLBACK` | `true` | Enable auth fallback when primary auth check fails |
| `AUTOPILOT_TIMEOUT_AUTH_CHECK` | `10` | Timeout in seconds for auth verification checks |

---

## Permission Model

### The Problem

Claude Code asks for permission before it runs tools such as file writes and shell commands. In an interactive terminal, you approve each action. Under cron or in a CI pipeline there is **no terminal**, so Claude waits indefinitely for an approval that never comes.

### TTY Detection

At startup, the dispatcher uses `[[ -t 0 ]]` to check whether stdin is a TTY.

- **Interactive** (TTY detected): The pipeline runs, and Claude asks for permissions as usual. Use this for manual testing.
- **Non-interactive** (no TTY, e.g., cron): The pipeline checks whether `AUTOPILOT_CLAUDE_FLAGS` contains `--dangerously-skip-permissions`. If the flag is missing, the dispatcher logs a `CRITICAL` error and exits at once, instead of letting Claude wait for 45 minutes.

### Enabling Unattended Operation

For cron or other unattended use, you **must** opt in:

```bash
# In autopilot.conf
AUTOPILOT_CLAUDE_FLAGS="--dangerously-skip-permissions"
```

Or via environment variable:

```bash
AUTOPILOT_CLAUDE_FLAGS="--dangerously-skip-permissions" autopilot-dispatch /path/to/project
```

This flag is not the default, on purpose. `--dangerously-skip-permissions` gives Claude unrestricted tool access, so the user should choose it explicitly.

### What This Means in Practice

| Mode | Permission flag needed? | What happens |
|------|------------------------|--------------|
| Manual run in terminal | No | Claude prompts interactively |
| Cron job | **Yes** | Pipeline exits with CRITICAL error if missing |
| Piped input (`echo \| autopilot-dispatch`) | **Yes** | Same as cron — no TTY detected |

---

## Account Setup

Autopilot works best when the dispatcher and reviewer use separate Claude Code accounts. The coder and fixer agents often run at the same time as the reviewer and merger agents. Separate accounts give each group its own API rate limit and keep billing separate.

### Single Account (Default)

When both `AUTOPILOT_CODER_CONFIG_DIR` and `AUTOPILOT_REVIEWER_CONFIG_DIR` are empty (the default), all agents use the system default `claude` command without overriding the config directory.

This is the simplest setup and works for most projects.

### Multi-Account Mode

You can use either or both options to separate coder and reviewer API usage for billing, rate limits or API keys.

#### Option A: Config File Variables

Set the config directory for each role in `autopilot.conf` or `.autopilot/config.conf`:

```bash
# In autopilot.conf
AUTOPILOT_CODER_CONFIG_DIR="/Users/you/.claude-account1"
AUTOPILOT_REVIEWER_CONFIG_DIR="/Users/you/.claude-account2"
```

When you set a role's config directory, Autopilot uses `CLAUDE_CONFIG_DIR=<dir>` for that role's Claude calls.

- **Coder config** (`AUTOPILOT_CODER_CONFIG_DIR`): The coder, fixer and test fixer agents use this directory.
- **Reviewer config** (`AUTOPILOT_REVIEWER_CONFIG_DIR`): The reviewer and merger agents use this directory. If the variable is empty, they use the system default Claude configuration instead of the coder config.
- **Spec review config** (`AUTOPILOT_SPEC_REVIEW_CONFIG_DIR`): The spec compliance reviewer uses this directory. If the variable is empty, the reviewer uses `AUTOPILOT_CODER_CONFIG_DIR`.
- **System default**: The diagnostician and summarizer agents always use the system default Claude configuration regardless of these settings.

#### Option B: launchd Account Numbers

The `autopilot-schedule` flags `--account`, `--dispatcher-account`, and `--reviewer-account` control which `CLAUDE_CONFIG_DIR` value goes into each launchd plist.

```bash
# Separate accounts: dispatcher on account 1, reviewer on account 2
autopilot-schedule --dispatcher-account 1 --reviewer-account 2 /path/to/project
```

The account number `N` maps to the config directory `~/.claude-account{N}/`:

| Account Argument | Resolved Config Directory | Used By |
|------------------|---------------------------|---------|
| `--dispatcher-account 1` | `~/.claude-account1/` | Dispatcher plist |
| `--reviewer-account 2` | `~/.claude-account2/` | Reviewer plist |
| `--account 3` | `~/.claude-account3/` | Both plists |

When `~/.claude-account{N}/` exists on disk, the generated plist includes a `CLAUDE_CONFIG_DIR` environment variable pointing to it. The entry point scripts (`autopilot-dispatch`, `autopilot-review`) inherit it from the launchd environment. They do **not** accept an account number as a positional argument.

If the resolved directory does not exist, no `CLAUDE_CONFIG_DIR` is set and the agent uses the system default Claude configuration.

#### How It Flows

Account isolation has two layers:

1. **launchd layer** (`autopilot-schedule`): Sets `CLAUDE_CONFIG_DIR` in the plist environment so the entry point script runs with that account's config directory.
2. **Config layer** (`AUTOPILOT_CODER_CONFIG_DIR` / `AUTOPILOT_REVIEWER_CONFIG_DIR`): The code that starts agents reads these variables when it builds each Claude command.

When you use launchd with `--dispatcher-account 1 --reviewer-account 2`, the dispatcher inherits `CLAUDE_CONFIG_DIR=~/.claude-account1` and the reviewer inherits `CLAUDE_CONFIG_DIR=~/.claude-account2`. Each agent uses the inherited config directory for Claude calls.

To select accounts by role, set `AUTOPILOT_CODER_CONFIG_DIR` and `AUTOPILOT_REVIEWER_CONFIG_DIR` in `autopilot.conf`. For example, the dispatcher's coder and merger can use different accounts.

### Setting Up Account Directories

Each config directory needs a valid Claude Code configuration, such as credentials and settings. Create each one by running `claude` once with that directory:

```bash
mkdir -p ~/.claude-account1 ~/.claude-account2

CLAUDE_CONFIG_DIR=~/.claude-account1 claude --version
CLAUDE_CONFIG_DIR=~/.claude-account2 claude --version
```

Then authenticate each account if using different API keys:

```bash
CLAUDE_CONFIG_DIR=~/.claude-account1 claude
# Complete login/setup for account 1

CLAUDE_CONFIG_DIR=~/.claude-account2 claude
# Complete login/setup for account 2
```

### Custom Claude Binary

You can specify a wrapper script or the path to a Claude binary.

```bash
AUTOPILOT_CLAUDE_CMD="/usr/local/bin/claude-custom"
```

The preflight check confirms that the configured command is on `PATH` or exists at the given path.

---

## Custom Reviewers

### Built-in Personas

Autopilot includes five reviewer personas in the `reviewers/` directory:

| Persona | File | Focus |
|---------|------|-------|
| **general** | `reviewers/general.md` | Correctness, clarity, error handling, naming, API contracts |
| **dry** | `reviewers/dry.md` | Code duplication, missed abstractions, magic values |
| **performance** | `reviewers/performance.md` | Algorithmic complexity, resource leaks, redundant I/O |
| **security** | `reviewers/security.md` | Injection attacks, auth issues, secrets exposure, input validation |
| **design** | `reviewers/design.md` | Contract drift, dead parameters, broken math, validation gaps |

All five run by default on every PR.

### Selecting Reviewers

To run only specific reviewers, set `AUTOPILOT_REVIEWERS` to a comma-separated list:

```bash
# Run only security and general reviews
AUTOPILOT_REVIEWERS="general,security"
```

### Adding Custom Personas

Create a markdown file in the `reviewers/` directory with the reviewer's prompt:

```bash
# reviewers/accessibility.md
cat > reviewers/accessibility.md << 'EOF'
You are a senior accessibility reviewer. Review the following PR diff for:

1. Missing ARIA attributes on interactive elements
2. Images without alt text
3. Color contrast issues in CSS changes
4. Missing keyboard navigation support
5. Screen reader compatibility problems

For each issue found, provide:
- The file and approximate location
- What the problem is
- How to fix it

If you find no accessibility issues, respond with exactly: NO_ISSUES_FOUND
EOF
```

Then add the reviewer to your config.

```bash
AUTOPILOT_REVIEWERS="general,dry,performance,security,design,accessibility"
```

### Reviewer Output Format

Each reviewer persona should use this output format:

- **Issues found:** Numbered list of issues with file references and suggested fixes.
- **No issues:** Respond with exactly `NO_ISSUES_FOUND`. When every reviewer returns it, the pipeline skips the fixer agent (clean-review skip).

---

## Codex Reviewer

Autopilot can also run OpenAI Codex as a reviewer, next to the Claude persona reviewers. Codex is a different model, so it may find issues that Claude misses.

### Setup

1. **Install the Codex CLI:**

```bash
npm install -g @openai/codex
```

2. **Set your OpenAI API key** (Codex uses separate billing from Anthropic):

```bash
export OPENAI_API_KEY="sk-..."
```

3. **Add `codex` to the reviewer list** in `autopilot.conf`:

```bash
AUTOPILOT_REVIEWERS="general,security,codex"
```

Codex is **not included in the default reviewer list**. If the list includes `codex` but the `codex` CLI is missing, Autopilot skips the Codex review and logs the reason.

### How It Works

When `codex` is in the reviewer list, Autopilot:

1. Runs `codex exec` with a structured output schema (`examples/codex-output-schema.json`)
2. Parses the JSON response for findings with `title`, `body`, `code_location`, and `confidence_score`
3. Filters findings below `AUTOPILOT_CODEX_MIN_CONFIDENCE` (default: 0.7) to reduce noise
4. Posts qualifying findings as inline PR comments prefixed with `🔍 **Codex Review:**`

### Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| `AUTOPILOT_CODEX_MODEL` | `o4-mini` | Model passed to `codex exec --model` |
| `AUTOPILOT_CODEX_MIN_CONFIDENCE` | `0.7` | Only post findings with confidence >= this threshold |
| `AUTOPILOT_TIMEOUT_CODEX` | `450` | Timeout in seconds for the Codex review call |

### Validation

Run `autopilot doctor` to verify Codex setup. When `codex` is in the reviewer list, doctor checks:

- The `codex` CLI is on PATH
- The `OPENAI_API_KEY` environment variable is set

### Confidence Tuning

- **0.9+**: Very selective — only high-confidence findings. Good for noisy repos.
- **0.7** (default): Balanced between signal and noise.
- **0.5**: More findings, but may include false positives.

---

## Interactive Reviewer Mode

By default, reviewers run in non-interactive (`--print`) mode. They receive the PR diff on stdin and have no tool access. In interactive mode, reviewers have full tool access and can explore the repository, read files, and run commands during the review.

### Global Enable

```bash
# In autopilot.conf
AUTOPILOT_REVIEWER_INTERACTIVE="true"
```

If you enable interactive mode globally, all reviewers use it. Interactive mode has a separate timeout (`AUTOPILOT_TIMEOUT_REVIEWER_INTERACTIVE`) that defaults to 300s (5 min).

### Per-Persona Override

Use the YAML frontmatter in a persona file to enable or disable interactive mode for that persona:

```markdown
---
interactive: true
---

You are a senior security reviewer...
```

Per-persona frontmatter overrides the global `AUTOPILOT_REVIEWER_INTERACTIVE` setting. You can run most reviewers in the faster print mode and give specific personas, such as security, full tool access.

### When to Use Interactive Mode

- **Print mode** (default) is fast and inexpensive. It works well for style and pattern-based reviews. The reviewer sees only the diff.
- **Interactive mode**: Slower and more expensive, but the reviewer can explore the whole codebase. Use it for security audits, architecture reviews, or design reviews that need to see how the changed code fits into the rest of the system.

---

## Context Files

The coder agent should read these reference documents before implementing each task.

### Automatic `project.md` Injection

If a `project.md` file exists in the project root, Autopilot adds it to the agent context **before** any files listed in `AUTOPILOT_CONTEXT_FILES`. It needs no configuration. See [Writing project.md](writing-project.md) for guidance on what to include.

It gives agents high-level project context: what the system does, key constraints, and an architectural overview.

### Manual Context Files

```bash
AUTOPILOT_CONTEXT_FILES="docs/spec.md:docs/api-reference.md:docs/design-decisions.md"
```

- Paths are **colon-separated** (like Unix `PATH`).
- Autopilot resolves relative paths from the project root.
- Autopilot uses absolute paths as-is.
- Autopilot skips missing files without warning.
- Autopilot concatenates multiple files with `---` between them.

Common uses:
- Project specification documents
- API references
- Architecture decision records
- Style guides

See [task-format.md](task-format.md) for details on how Autopilot uses context files in tasks.

---

## Test Command

### Auto-Detection

When `AUTOPILOT_TEST_CMD` is empty (the default), Autopilot detects the test framework by checking for project files. Supported frameworks include pytest, npm test, bats, cargo test, go test, RSpec, Gradle, Maven, and make test.

See [Project Types](project-types.md) for the full detection order, supported lint tools, manual configuration for unsupported languages, and test output parsing.

### Custom Test Command

Override auto-detection for projects with non-standard setups:

```bash
# Run a specific test suite
AUTOPILOT_TEST_CMD="make test-integration"

# Run tests with specific flags
AUTOPILOT_TEST_CMD="pytest tests/ -x --timeout=60"

# Run multiple test steps
AUTOPILOT_TEST_CMD="npm run lint && npm test"
```

When `AUTOPILOT_TEST_CMD` is set, Autopilot does not use auto-detection or its allowlist.

---

## Spec Compliance Review

Autopilot periodically checks whether merged PRs comply with your project specification:

```bash
# Run spec review every 5 merged tasks (default)
AUTOPILOT_SPEC_REVIEW_INTERVAL=5

# Disable spec review
AUTOPILOT_SPEC_REVIEW_INTERVAL=0
```

When triggered, the spec reviewer fetches the last 5 merged PR diffs, compares them against the project spec, and files a GitHub issue if deviations are found.

---

## Example Configurations

### Minimal (Interactive Testing)

```bash
# autopilot.conf — bare minimum
# No config needed! Just run: autopilot-dispatch /path/to/project
```

### Standard Cron Setup

```bash
# autopilot.conf — typical unattended setup
AUTOPILOT_CLAUDE_FLAGS="--dangerously-skip-permissions"
AUTOPILOT_CONTEXT_FILES="docs/spec.md"
```

### Large Project with Custom Tests

```bash
# autopilot.conf
AUTOPILOT_CLAUDE_FLAGS="--dangerously-skip-permissions"
AUTOPILOT_TIMEOUT_CODER=3600
AUTOPILOT_TEST_CMD="make test-all"
AUTOPILOT_TIMEOUT_TEST_GATE=600
AUTOPILOT_MAX_RETRIES=3
AUTOPILOT_MAX_DIFF_BYTES=1000000
```

### Multi-Account with Selective Reviews

```bash
# autopilot.conf
AUTOPILOT_CLAUDE_FLAGS="--dangerously-skip-permissions"
AUTOPILOT_CODER_CONFIG_DIR="/Users/dev/.claude-coder"
AUTOPILOT_REVIEWER_CONFIG_DIR="/Users/dev/.claude-reviewer"
AUTOPILOT_REVIEWERS="general,security,design"
AUTOPILOT_SPEC_REVIEW_INTERVAL=10
```

### Local Overrides

Use `.autopilot/config.conf` for machine-specific settings that shouldn't be committed:

```bash
# .autopilot/config.conf — not committed to git
AUTOPILOT_CODER_CONFIG_DIR="/Users/me/.claude-account1"
AUTOPILOT_REVIEWER_CONFIG_DIR="/Users/me/.claude-account2"
```

---

## Live Test Configuration

The `autopilot live-test run` command uses its own config file (`examples/live-test-autopilot.conf`), with values set for fast, cheap test runs:

| Variable | Live Test Value | Purpose |
|----------|----------------|---------|
| `AUTOPILOT_CLAUDE_MODEL` | `claude-haiku-4-5-20251001` | Fast, cheap model for trivial tasks |
| `AUTOPILOT_TIMEOUT_CODER` | `300` | 5 min (tasks are trivial) |
| `AUTOPILOT_TIMEOUT_FIXER` | `180` | 3 min |
| `AUTOPILOT_TIMEOUT_REVIEWER` | `180` | 3 min |
| `AUTOPILOT_TIMEOUT_MERGER` | `180` | 3 min |
| `AUTOPILOT_TEST_CMD` | `pytest` | Explicit (no auto-detection) |
| `AUTOPILOT_REVIEWERS` | `general,dry,performance,security,design` | All 5 personas |

The live test creates a minimal Python math library project with 6 tasks (see `examples/live-test-tasks.md`). Each task is designed for Haiku to complete in one agent pass.

To customize the live test config, edit `examples/live-test-autopilot.conf` in your Autopilot installation directory.

### Convenience targets

```bash
make live-test          # Local-only run (no GitHub repo)
make live-test-github   # Creates a real GitHub repo for the test
```

---

## Inspecting Effective Config

At startup, the dispatcher writes the effective configuration and the source of each value to `.autopilot/logs/pipeline.log`:

```
  AUTOPILOT_CLAUDE_CMD=claude [default]
  AUTOPILOT_CLAUDE_FLAGS=--dangerously-skip-permissions [autopilot.conf]
  AUTOPILOT_TIMEOUT_CODER=3600 [env]
  AUTOPILOT_REVIEWERS=general,security [.autopilot/config.conf]
  ...
```

The log lists each variable's value and source. The source is `[default]`, `[autopilot.conf]`, `[.autopilot/config.conf]`, or `[env]`.
