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
# statusline keeps writing them. Missing knowledge cannot justify a block (the file might
# never be refreshed, e.g. in a headless session), so tell the agent once per stale_after.

# Prints why the state cannot be trusted, or nothing if it can.
state_problem() {
  jq -rs --argjson now "$now" --argjson max "$stale_after" '
    # A window may be absent (null). Otherwise it needs the fields check_window can use.
    def usable: . == null or (type == "object"
      and (.used_percentage | tostring | test("^[0-9]+([.][0-9]+)?$"))
      and (.resets_at | tostring | test("^[0-9]+$")));
    .[0] as $s
    | if ($s | type) != "object" or ($s.updated_at | type) != "number"
        or ([$s.five_hour, $s.seven_day] | all(usable) | not) then "unreadable"
      elif $now - $s.updated_at > $max then
        "\(($now - $s.updated_at) / 60 | floor) minutes old (last known: "
        + (if $s.five_hour == null then "no 5-hour window"
           elif ($s.five_hour.resets_at | tonumber) <= $now then "a 5-hour window that has reset since"
           else "5-hour window at \($s.five_hour.used_percentage)%" end) + ")"
      elif $s.updated_at - $now > $max then "dated in the future (is the system clock right?)"
      else empty end' "$state_file" 2>/dev/null || echo "unreadable"
}

warn_if_unknown() {
  [ "$event" = "PreToolUse" ] || return
  problem=$(state_problem)
  [ -z "$problem" ] && return

  # "<agent or session id> <time of last warning>" per line, expired lines are dropped
  # (also those from the future, else a corrected clock would mute the notice).
  warned_file="$HOME/.claude/rate-limit-stale-warned"
  who=$(printf '%s' "$input" | jq -r '.agent_id // .session_id // "unknown" | tostring | gsub("[^A-Za-z0-9_-]"; "")')
  recent=$(awk -v now="$now" -v ttl="$stale_after" '$2 + ttl > now && $2 <= now + ttl' "$warned_file" 2>/dev/null)
  case "
$recent" in *"
$who "*) return ;; esac

  # A read can collide with the statusline replacing the file: look again before warning.
  if [ "$problem" = "unreadable" ]; then
    sleep 1
    [ -f "$state_file" ] || return
    problem=$(state_problem)
    [ -z "$problem" ] && return
  fi

  printf '%s\n%s %s\n' "$recent" "$who" "$now" > "$warned_file.tmp.$$" 2>/dev/null &&
    mv -f "$warned_file.tmp.$$" "$warned_file" 2>/dev/null
  rm -f "$warned_file.tmp.$$" 2>/dev/null

  jq -n --arg text "Claude Code usage data is $problem. Real usage may be much higher than known, and the rate-limit guard cannot see it. This call was not blocked, but save your progress now (e.g. commit finished work) and avoid long steps that would be left half-done if the limit is hit." \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $text}}'
}

if [ -z "$block_reason" ]; then
  warn_if_unknown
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
