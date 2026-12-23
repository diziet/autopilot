#!/usr/bin/env bash
# Network error detection for Autopilot.
# Provides _is_network_error() to distinguish transient network failures
# from real task failures, so network errors do not use up the retry budget.

# Skip this file if the shell has already sourced it.
[[ -n "${_AUTOPILOT_NETWORK_ERRORS_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_NETWORK_ERRORS_LOADED=1

# Check if a failure message indicates a network error.
_is_network_error() {
  local failure_output="$1"

  [[ -z "$failure_output" ]] && return 1

  # Check log output from gh, git, or the claude CLI for these patterns.
  # A match indicates a network failure.
  local patterns=(
    "Could not resolve host"
    "Connection refused"
    "Connection timed out"
    "Connection reset by peer"
    "Network is unreachable"
    "No route to host"
    "Failed to connect"
    "SSL connection"
    "unable to access"
    "Could not read from remote repository"
    "fatal: unable to access"
    "HTTP 502"
    "HTTP 503"
    "HTTP 504"
    "connect ETIMEDOUT"
    "connect ECONNREFUSED"
    "getaddrinfo ENOTFOUND"
    "socket hang up"
    "EHOSTUNREACH"
    "request to .* failed"
    "unable to look up"
    "Name or service not known"
    # Claude API errors (529 overloaded, 500 internal, rate limits).
    "HTTP 529"
    "529 Overloaded"
    "overloaded_error"
    "HTTP 500"
    "500 Internal Server Error"
    "internal_server_error"
    "api_error"
    "APIError"
    "rate_limit"
    "rate limit"
    "RateLimitError"
    "Too many requests"
    "service_unavailable"
  )

  local pattern
  for pattern in "${patterns[@]}"; do
    if echo "$failure_output" | grep -qi "$pattern" 2>/dev/null; then
      return 0
    fi
  done

  return 1
}

# Return the path to the last error capture file.
_last_error_file() {
  echo "${1:-.}/.autopilot/last_error"
}

# Read the last captured stderr from external commands.
_get_recent_failure_output() {
  local project_dir="$1"
  local err_file
  err_file="$(_last_error_file "$project_dir")"

  [[ -f "$err_file" ]] || return 0

  cat "$err_file" 2>/dev/null || true
}
