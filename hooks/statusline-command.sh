#!/bin/sh
input=$(cat)

cwd=$(echo "$input" | jq -r '.cwd // .workspace.current_dir // empty')
model=$(echo "$input" | jq -r '.model.display_name // empty')
used=$(echo "$input" | jq -r '.context_window.used_percentage // empty')

has_rl=$(echo "$input" | jq -r 'has("rate_limits")')
if [ "$has_rl" = "true" ]; then
  state_file="$HOME/.claude/rate-limit-state.json"
  session=$(echo "$input" | jq -r '.session_id // "" | tostring | gsub("[^A-Za-z0-9_-]"; "")')
  tmp_file="$state_file.tmp.${session:-$$}"

  # Every open session writes this one file, and each only knows the usage from its
  # own last API response. With a refreshInterval an idle session keeps re-sending an
  # old, lower number, so merge per window instead of overwriting: the later reset
  # wins, and within one window usage only grows, so the higher value wins. The
  # session that stored a value may still lower it (e.g. after a plan change).
  # 300 s: tolerance for the same window being reported with a slightly moved reset.
  if echo "$input" | jq --argjson now "$(date +%s)" --arg session "$session" \
    --arg cached "$(cat "$state_file" 2>/dev/null)" '
      def live: type == "object" and (.used_percentage | type) == "number"
        and (.resets_at | type) == "number" and .resets_at > $now;
      def merge($new; $old):
        if ($old | live | not) or $old.session == $session then $new
        elif ($new | live | not) then $old
        elif $new.resets_at > $old.resets_at + 300 then $new
        elif $new.resets_at < $old.resets_at - 300 then $old
        elif $new.used_percentage >= $old.used_percentage then $new
        else $old end;
      def tag: if type == "object" then . + {session: $session} else . end;
      ([$cached | fromjson? | objects][0] // {}) as $old
      | {five_hour: merge(.rate_limits.five_hour | tag; $old.five_hour),
         seven_day: merge(.rate_limits.seven_day | tag; $old.seven_day),
         updated_at: $now}' > "$tmp_file" 2>/dev/null; then
    # Rename instead of writing in place: a hook must never read a half-written file.
    mv -f "$tmp_file" "$state_file" 2>/dev/null
  fi
  rm -f "$tmp_file" 2>/dev/null
fi
rl5=$(echo "$input" | jq -r '.rate_limits.five_hour.used_percentage // empty')
rl7=$(echo "$input" | jq -r '.rate_limits.seven_day.used_percentage // empty')

parts=""

[ -n "$cwd" ] && parts="$cwd"

[ -n "$model" ] && {
  if [ -n "$parts" ]; then parts="$parts | $model"; else parts="$model"; fi
}

[ -n "$used" ] && {
  ctx=$(printf "ctx: %.0f%%" "$used")
  if [ -n "$parts" ]; then parts="$parts | $ctx"; else parts="$ctx"; fi
}

[ -n "$rl5" ] && [ -n "$rl7" ] && {
  rl=$(printf "5h:%.0f%% 7d:%.0f%%" "$rl5" "$rl7")
  if [ -n "$parts" ]; then parts="$parts | $rl"; else parts="$rl"; fi
}

printf "%s" "$parts"
