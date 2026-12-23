#!/usr/bin/env bash
# Timer instrumentation for sub-step timing within pipeline phases.
# Provides _timer_start/_timer_log helpers that produce greppable TIMER log lines.
# timer_log() in lib/metrics.sh computes the elapsed time and writes the log line.

# Guard against double-sourcing.
[[ -n "${_AUTOPILOT_TIMER_LOADED:-}" ]] && return 0
readonly _AUTOPILOT_TIMER_LOADED=1

# Source metrics.sh for timer_log (which also sources state.sh for log_msg).
# shellcheck source=lib/metrics.sh
source "${BASH_SOURCE[0]%/*}/metrics.sh"

# Global variable holding the epoch timestamp of the last _timer_start call.
# Each _timer_log resets it so the next sub-step starts from zero.
_TIMER_EPOCH=""

# Store the current time in _TIMER_EPOCH as seconds since the epoch.
_timer_start() {
  _TIMER_EPOCH="$(date +%s)"
}

# Log the elapsed time since _timer_start with the TIMER prefix so grep can find it.
_timer_log() {
  local project_dir="$1"
  local label="$2"

  if [[ -z "$_TIMER_EPOCH" ]]; then
    log_msg "$project_dir" "WARNING" "TIMER: ${label} (no start recorded)"
    return 0
  fi

  timer_log "$project_dir" "$label" "$_TIMER_EPOCH"

  # Reset the timer for the next sub-step.
  _TIMER_EPOCH="$(date +%s)"
}
