#!/usr/bin/env bash
#
# uptime-check.sh — Cron-friendly website uptime monitor with ntfy.sh alerts
#
# Checks if a website returns HTTP 200. If the site is down, sends up to 3
# push notifications via ntfy.sh. Resets the alert counter when the site
# recovers. Only logs failures and recoveries (routine UP checks are silent).
# Recovery messages include the total downtime duration.
#
# Cron entry (every 5 minutes):
#   */5 * * * * /path/to/uptime-check.sh
#
# ntfy.sh setup:
#   1. Pick a unique topic name (e.g. "mysite-uptime-abc123")
#   2. Subscribe to it in the ntfy app (Android/iOS) or at https://ntfy.sh/<TOPIC>
#   3. Set NTFY_TOPIC below to that same topic name
#

set -euo pipefail

# =============================================================================
# CONFIGURATION — edit these values
# =============================================================================

# The URL to monitor
URL="https://www.example.com"

# ntfy.sh topic — pick something unique and hard to guess
NTFY_TOPIC=""

# ntfy.sh server (default is the public server; can self-host)
NTFY_SERVER="https://ntfy.sh"

# Maximum number of alert notifications to send per outage
MAX_ALERTS=3

# State file — tracks how many alerts have been sent for the current outage
STATE_FILE="/tmp/uptime-check.state"

# Log file — set to "" to disable logging
LOG_FILE="/var/log/uptime-check.log"

# Curl timeout in seconds (connect + max time)
CURL_CONNECT_TIMEOUT=10
CURL_MAX_TIME=30

# Priority for ntfy messages (1=min, 3=default, 5=max)
NTFY_PRIORITY_DOWN=5
NTFY_PRIORITY_RECOVERY=3

# =============================================================================
# FUNCTIONS
# =============================================================================

log() {
  local message="$1"
  local timestamp
  timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

  # Always write to stdout (useful when running manually)
  echo "[$timestamp] $message"

  # Append to log file if configured
  if [[ -n "$LOG_FILE" ]]; then
    echo "[$timestamp] $message" >>"$LOG_FILE" 2>/dev/null || true
  fi
}

read_state() {
  # Returns "alert_count|down_since" (e.g. "2|1710853200")
  # Returns "0|" if no outage is active
  if [[ -f "$STATE_FILE" ]]; then
    local raw
    raw="$(cat "$STATE_FILE" 2>/dev/null || echo "0|")"
    local count down_since
    count="${raw%%|*}"
    down_since="${raw#*|}"
    # Validate count is a number
    if [[ ! "$count" =~ ^[0-9]+$ ]]; then
      count=0
    fi
    # Validate down_since is a number (epoch)
    if [[ ! "$down_since" =~ ^[0-9]+$ ]]; then
      down_since=""
    fi
    echo "${count}|${down_since}"
  else
    echo "0|"
  fi
}

write_state() {
  local count="$1"
  local down_since="$2"
  echo "${count}|${down_since}" >"$STATE_FILE"
}

reset_state() {
  write_state 0 ""
}

format_duration() {
  local seconds="$1"
  local days=$((seconds / 86400))
  local hours=$(((seconds % 86400) / 3600))
  local minutes=$(((seconds % 3600) / 60))
  local secs=$((seconds % 60))

  local parts=()
  [[ $days -gt 0 ]] && parts+=("${days}d")
  [[ $hours -gt 0 ]] && parts+=("${hours}h")
  [[ $minutes -gt 0 ]] && parts+=("${minutes}m")
  [[ $secs -gt 0 || ${#parts[@]} -eq 0 ]] && parts+=("${secs}s")

  local IFS=" "
  echo "${parts[*]}"
}

send_notification() {
  local title="$1"
  local message="$2"
  local priority="${3:-3}"
  local tags="${4:-warning}"

  curl -s \
    -H "Title: ${title}" \
    -H "Priority: ${priority}" \
    -H "Tags: ${tags}" \
    -d "${message}" \
    "${NTFY_SERVER}/${NTFY_TOPIC}" >/dev/null 2>&1

  return $?
}

# =============================================================================
# MAIN
# =============================================================================

# Get the HTTP status code
http_status=$(curl -s -o /dev/null -w "%{http_code}" \
  --connect-timeout "$CURL_CONNECT_TIMEOUT" \
  --max-time "$CURL_MAX_TIME" \
  "$URL" 2>/dev/null) || http_status="000"

# Read current outage state
state="$(read_state)"
alert_count="${state%%|*}"
down_since="${state#*|}"

if [[ "$http_status" == "200" ]]; then
  # ---- SITE IS UP ----

  if [[ "$alert_count" -gt 0 ]]; then
    # Site just recovered — calculate downtime, notify, and reset
    now="$(date '+%s')"
    if [[ -n "$down_since" ]]; then
      duration_secs=$((now - down_since))
      duration="$(format_duration "$duration_secs")"
    else
      duration="unknown"
    fi

    log "RECOVERY (200) — site is back online. Downtime: ${duration}."
    send_notification \
      "Site Recovered" \
      "${URL} is back online (HTTP 200). Downtime: ${duration}." \
      "$NTFY_PRIORITY_RECOVERY" \
      "white_check_mark"
    reset_state
  fi
else
  # ---- SITE IS DOWN ----

  # Record outage start time on the first failure
  if [[ -z "$down_since" ]]; then
    down_since="$(date '+%s')"
  fi

  if [[ "$alert_count" -lt "$MAX_ALERTS" ]]; then
    # Send an alert
    new_count=$((alert_count + 1))
    send_result="FAILED"

    if send_notification \
      "Site Down" \
      "${URL} returned HTTP ${http_status}. Alert ${new_count} of ${MAX_ALERTS}." \
      "$NTFY_PRIORITY_DOWN" \
      "rotating_light"; then
      send_result="sent"
    fi

    write_state "$new_count" "$down_since"
    log "DOWN (${http_status}) — alert ${new_count}/${MAX_ALERTS} ${send_result}."
  else
    write_state "$alert_count" "$down_since"
    log "DOWN (${http_status}) — max alerts (${MAX_ALERTS}) already sent. Suppressing."
  fi
fi
