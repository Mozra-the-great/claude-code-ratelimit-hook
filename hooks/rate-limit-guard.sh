#!/bin/sh
# Blocks tool use / new prompts once a Claude Code rate-limit window (5h or 7d)
# hits the configured threshold, until that window's reset time has passed.
# State is populated by statusline-command.sh from the official
# rate_limits.{five_hour,seven_day} fields Claude Code passes to the statusline.

input=$(cat)
event=$(printf '%s' "$input" | jq -r '.hook_event_name // empty')
tool_name=$(printf '%s' "$input" | jq -r '.tool_name // empty')

# Tools that must stay usable even while blocked, so Claude can arrange or
# manage the autonomous resume (e.g. arming a wakeup for reset time).
case "$tool_name" in
  ScheduleWakeup|CronCreate|CronDelete|CronList) exit 0 ;;
esac

state_file="$HOME/.claude/rate-limit-state.json"
threshold_five_hour=95
threshold_seven_day=98
# State older than this many seconds is stale: warn, but do not block (see below).
stale_after=900

[ -f "$state_file" ] || exit 0

now=$(date +%s)
block_reason=""

check_window() {
  win_label="$1"
  win_key="$2"
  threshold="$3"
  used=$(jq -r ".${win_key}.used_percentage // empty" "$state_file" 2>/dev/null)
  resets_at=$(jq -r ".${win_key}.resets_at // empty" "$state_file" 2>/dev/null)

  [ -z "$used" ] && return
  [ -z "$resets_at" ] && return
  case "$resets_at" in ''|*[!0-9]*) return ;; esac

  # Window already rolled over since state was cached -> not blocked.
  [ "$now" -ge "$resets_at" ] && return

  over=$(awk -v u="$used" -v t="$threshold" 'BEGIN{print (u+0>=t+0)?"1":"0"}')
  if [ "$over" = "1" ]; then
    reset_human=$(date -d "@$resets_at" '+%Y-%m-%d %H:%M %Z' 2>/dev/null)
    [ -z "$reset_human" ] && reset_human=$(date -r "$resets_at" '+%Y-%m-%d %H:%M %Z' 2>/dev/null)
    [ -z "$reset_human" ] && reset_human="timestamp $resets_at"
    block_reason="Claude Code usage limit reached: $win_label window at ${used}% (>= ${threshold}%). Resets at ${reset_human} (local time, unix ${resets_at}). Wait until then before continuing."
  fi
}

check_window "5-hour" "five_hour" "$threshold_five_hour"
[ -z "$block_reason" ] && check_window "7-day" "seven_day" "$threshold_seven_day"

# Nothing over its threshold - but the numbers are only worth something while the
# statusline keeps writing them. A stale file cannot justify a block (it might never be
# refreshed, e.g. in a headless session), so tell the agent once per stale_after instead.
warn_if_stale() {
  [ "$event" = "PreToolUse" ] || return
  updated_at=$(jq -r '.updated_at // empty' "$state_file" 2>/dev/null)
  used=$(jq -r '.five_hour.used_percentage // empty' "$state_file" 2>/dev/null)
  resets_at=$(jq -r '.five_hour.resets_at // empty' "$state_file" 2>/dev/null)
  [ -z "$used" ] && return
  case "$updated_at" in ''|*[!0-9]*) return ;; esac
  case "$resets_at" in ''|*[!0-9]*) return ;; esac
  [ "$now" -ge "$resets_at" ] && return
  age=$((now - updated_at))
  [ "$age" -le "$stale_after" ] && return

  # "<agent or session id> <time of last warning>" per line, expired lines are dropped.
  warned_file="$HOME/.claude/rate-limit-stale-warned"
  who=$(printf '%s' "$input" | jq -r '.agent_id // .session_id // "unknown" | tostring | gsub("[^A-Za-z0-9_-]"; "")')
  recent=$(awk -v now="$now" -v ttl="$stale_after" '$2 + ttl > now' "$warned_file" 2>/dev/null)
  case "
$recent" in *"
$who "*) return ;; esac
  printf '%s\n%s %s\n' "$recent" "$who" "$now" > "$warned_file.tmp.$$" 2>/dev/null &&
    mv -f "$warned_file.tmp.$$" "$warned_file" 2>/dev/null
  rm -f "$warned_file.tmp.$$" 2>/dev/null

  jq -n --arg text "Claude Code usage data is $((age / 60)) minutes old (last known: 5-hour window at ${used}%). Real usage may be much higher, and the rate-limit guard cannot see it. This call was not blocked, but save your progress now (e.g. commit finished work) and avoid long steps that would be left half-done if the limit is hit." \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $text}}'
}

if [ -z "$block_reason" ]; then
  warn_if_stale
  exit 0
fi

case "$event" in
  PreToolUse)
    jq -n --arg reason "$block_reason" \
      '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $reason}}'
    ;;
  *)
    jq -n --arg reason "$block_reason" '{decision: "block", reason: $reason}'
    ;;
esac

exit 0
