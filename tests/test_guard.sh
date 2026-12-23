#!/bin/sh
# Behaviour tests for hooks/rate-limit-guard.sh.
#
# Contract (read from the script): the guard ALWAYS exits 0. "Blocked" is signalled
# on stdout as JSON, in the shape the event expects:
#   PreToolUse        {hookSpecificOutput:{hookEventName:"PreToolUse",
#                      permissionDecision:"deny", permissionDecisionReason:<reason>}}
#   anything else     {decision:"block", reason:<reason>}      (UserPromptSubmit)
# "Not blocked" is exit 0 with empty stdout, or, on stale or unreadable state, with only an
# additionalContext notice (at most once per agent and 15 minutes).
# Thresholds: five_hour 95, seven_day 98.

# shellcheck source=/dev/null  # tests/lib.sh, linted on its own
. "$(dirname -- "$0")/lib.sh"

GUARD=$ROOT/hooks/rate-limit-guard.sh
NOW=$(date +%s)
FUTURE=$((NOW + 3600))
FUTURE_2=$((NOW + 7200))
PAST=$((NOW - 3600))

# run_guard <event> <tool>  -> sets OUT and RC
run_guard() {
  payload=$(jq -n --arg e "$1" --arg t "$2" \
    '{hook_event_name: $e} + (if $t == "" then {} else {tool_name: $t} end)')
  OUT=$(printf '%s' "$payload" | "$TEST_SH" "$GUARD" 2>/dev/null)
  RC=$?
}

# assert_allowed <name> [event] [tool]
assert_allowed() {
  run_guard "${2:-PreToolUse}" "${3:-Bash}"
  assert_eq "$1 (exit code)" "0" "$RC"
  assert_eq "$1 (no output)" "" "$OUT"
}

# assert_denied <name> <reason fragment> [event] [tool]   (PreToolUse deny shape)
assert_denied() {
  run_guard "${3:-PreToolUse}" "${4:-Bash}"
  assert_eq "$1 (exit code)" "0" "$RC"
  assert_eq "$1 (decision)" "deny" \
    "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.permissionDecision // "none"')"
  assert_eq "$1 (event name)" "PreToolUse" \
    "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.hookEventName // "none"')"
  reason=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason // ""')
  assert_contains "$1 (reason)" "$reason" "$2"
}

# ── no data: fail open ───────────────────────────────────────────────────────
fresh_home
assert_allowed "no state file"

write_state null 0 null 0
assert_allowed "both windows null"

# ── below threshold ──────────────────────────────────────────────────────────
write_state 10 "$FUTURE" 20 "$FUTURE_2"
assert_allowed "both windows below threshold"

write_state 94 "$FUTURE" 97 "$FUTURE_2"
assert_allowed "one point under both thresholds"

write_state 94.99 "$FUTURE" 97.99 "$FUTURE_2"
assert_allowed "fractional just under both thresholds"

# ── five_hour ────────────────────────────────────────────────────────────────
write_state 95 "$FUTURE" 10 "$FUTURE_2"
assert_denied "five_hour at 95, future reset" "5-hour window at 95%"
assert_contains "reason names the threshold" "$reason" ">= 95%"
assert_contains "reason carries the unix reset time" "$reason" "unix $FUTURE"
assert_contains "reason tells the model to wait" "$reason" "Wait until then"

write_state 100 "$FUTURE" 10 "$FUTURE_2"
assert_denied "five_hour at 100" "5-hour window at 100%"

write_state 95.0 "$FUTURE" 10 "$FUTURE_2"
assert_denied "five_hour at 95.0 (float)" "5-hour window"

write_state 99 "$PAST" 10 "$FUTURE_2"
assert_allowed "five_hour over threshold but reset already passed"

write_state 99 "$NOW" 10 "$FUTURE_2"
assert_allowed "five_hour reset exactly now counts as rolled over"

# ── seven_day ────────────────────────────────────────────────────────────────
write_state 10 "$FUTURE" 98 "$FUTURE_2"
assert_denied "seven_day at 98, future reset" "7-day window at 98%"
assert_contains "reason names the 7-day threshold" "$reason" ">= 98%"
assert_contains "reason carries the 7-day reset time" "$reason" "unix $FUTURE_2"

write_state 10 "$FUTURE" 97.9 "$FUTURE_2"
assert_allowed "seven_day at 97.9"

write_state 10 "$FUTURE" 99 "$PAST"
assert_allowed "seven_day over threshold but reset already passed"

# 95% is only a limit for the 5-hour window, not for the 7-day one
write_state 10 "$FUTURE" 95 "$FUTURE_2"
assert_allowed "seven_day at 95 is below its own threshold"

# ── both windows ─────────────────────────────────────────────────────────────
write_state 96 "$FUTURE" 99 "$FUTURE_2"
assert_denied "both over: the 5-hour window is reported" "5-hour window at 96%"
assert_not_contains "both over: only one reason" "$reason" "7-day"

write_state 96 "$PAST" 99 "$FUTURE_2"
assert_denied "5-hour rolled over, 7-day still blocks" "7-day window at 99%"

# ── whitelisted tools stay usable while blocked ──────────────────────────────
write_state 99 "$FUTURE" 99 "$FUTURE_2"
for tool in ScheduleWakeup CronCreate CronDelete CronList; do
  assert_allowed "whitelisted tool $tool while blocked" PreToolUse "$tool"
done
assert_denied "Bash is blocked" "usage limit reached" PreToolUse Bash
assert_denied "Edit is blocked" "usage limit reached" PreToolUse Edit
# the whitelist is an exact match, not a prefix match
assert_denied "CronCreateExtra is not whitelisted" "usage limit reached" PreToolUse CronCreateExtra
assert_denied "event without a tool name is blocked" "usage limit reached" PreToolUse ""

# ── event shapes ─────────────────────────────────────────────────────────────
write_state 99 "$FUTURE" 10 "$FUTURE_2"
run_guard UserPromptSubmit ""
assert_eq "UserPromptSubmit exit code" "0" "$RC"
assert_eq "UserPromptSubmit decision" "block" "$(printf '%s' "$OUT" | jq -r '.decision // "none"')"
assert_contains "UserPromptSubmit reason" "$(printf '%s' "$OUT" | jq -r '.reason // ""')" "5-hour window at 99%"
assert_eq "UserPromptSubmit has no PreToolUse envelope" "null" \
  "$(printf '%s' "$OUT" | jq -c '.hookSpecificOutput')"

# ── stale state: warn, never block ───────────────────────────────────────────
# run_as <agent_id> [event]  -> sets OUT and RC; an empty id is the main session
run_as() {
  OUT=$(jq -n --arg e "${2:-PreToolUse}" --arg a "$1" \
    '{hook_event_name: $e, tool_name: "Bash", session_id: "main-1"}
     + (if $a == "" then {} else {agent_id: $a, agent_type: "worker"} end)' |
    "$TEST_SH" "$GUARD" 2>"$TEST_TMP/guard.err")
  RC=$?
}
# assert_warned <name> <fragment>
assert_warned() {
  assert_eq "$1 (exit code)" "0" "$RC"
  assert_eq "$1 (no decision)" "null" \
    "$(printf '%s' "$OUT" | jq -c '.hookSpecificOutput.permissionDecision')"
  assert_contains "$1 (notice)" \
    "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // ""')" "$2"
  assert_eq "$1 (no stderr)" "" "$(cat "$TEST_TMP/guard.err")"
}
# ago <seconds>: sampled at use, the suite can run for minutes on a slow machine
ago() { echo "$(($(date +%s) - $1))"; }
WARNED=$HOME/.claude/rate-limit-stale-warned

fresh_home
write_state 33 "$FUTURE" 20 "$FUTURE_2" "$(ago 4200)"
run_as agent-a
assert_warned "stale: a subagent is told" "minutes old (last known: 5-hour window at 33%)"
run_as agent-a
assert_eq "stale: the same agent is not told again" "" "$OUT"
run_as agent-b
assert_warned "stale: another agent is told" "minutes old"
run_as ""
assert_warned "stale: the main session is told" "minutes old"
run_as agent-a
assert_eq "stale: agent-a is still remembered" "" "$OUT"

echo "agent-a $(ago 1000)" > "$WARNED"
run_as agent-a
assert_warned "stale: told again after the quiet period" "minutes old"
assert_eq "stale: expired entries are dropped" "1" "$(grep -c agent-a "$WARNED")"

fresh_home
write_state 33 "$FUTURE" 20 "$FUTURE_2" "$(ago 4200)"
run_as "" UserPromptSubmit
assert_eq "stale: prompts pass silently" "" "$OUT"

write_state 33 "$FUTURE" 20 "$FUTURE_2" "$(ago 600)"
assert_allowed "ten minutes old is still fresh"

assert_no_file "no marker without a warning" "$WARNED"

# the old window no longer counts, but nothing is known about the current one
write_state 99 "$PAST" 20 "$FUTURE_2" "$(ago 4200)"
run_as agent-a
assert_warned "stale, 5-hour window has reset" "a 5-hour window that has reset since"

fresh_home
write_state null 0 20 "$FUTURE_2" "$(ago 4200)"
run_as agent-a
assert_warned "stale, no 5-hour window" "no 5-hour window"

# ── wrong clock ──────────────────────────────────────────────────────────────
fresh_home
write_state 33 "$FUTURE" 20 "$FUTURE_2" "$(ago -600)"
assert_allowed "ten minutes ahead is tolerated"

write_state 33 "$FUTURE" 20 "$FUTURE_2" "$(ago -86400)"
run_as agent-a
assert_warned "state from the future" "dated in the future"

echo "agent-a $(ago -86400)" > "$WARNED"
run_as agent-a
assert_warned "a marker from the future does not mute the notice" "dated in the future"

# ── unreadable state: warn, never block, never an error ──────────────────────
# `sleep` (the pause before the second look) is stubbed. DURING_SLEEP says what happens to
# the state file meanwhile: "delete", or the path of a file that replaces it.
mkdir -p "$TEST_TMP/bin"
cat > "$TEST_TMP/bin/sleep" <<'STUB'
#!/bin/sh
case "${DURING_SLEEP:-}" in
  "") ;;
  delete) rm -f "$STATE" ;;
  *) cp "$DURING_SLEEP" "$STATE" ;;
esac
STUB
chmod +x "$TEST_TMP/bin/sleep"
PATH=$TEST_TMP/bin:$PATH
STATE=$HOME/.claude/rate-limit-state.json

# assert_unreadable <name> <file content>
assert_unreadable() {
  rm -f "$WARNED"
  printf '%s' "$2" > "$STATE"
  run_as agent-a
  assert_warned "$1" "unreadable"
  run_as agent-a
  assert_eq "$1 (only once)" "" "$OUT"
}

fresh_home
AT=$(ago 0)
assert_unreadable "empty file" ""
assert_unreadable "half-written file" '{"five_hour": {"used_perc'
assert_unreadable "not json" "not json at all"
assert_unreadable "not an object" "[]"
assert_unreadable "empty object" "{}"
assert_unreadable "malformed updated_at" '{"five_hour": null, "seven_day": null, "updated_at": "soon"}'
for bad in '"soon"' '"12abc"' -5 1.5 '""' null; do
  assert_unreadable "resets_at $bad" \
    "{\"five_hour\": {\"used_percentage\": 99, \"resets_at\": $bad}, \"seven_day\": null, \"updated_at\": $AT}"
done
assert_unreadable "missing used_percentage" \
  "{\"five_hour\": {\"resets_at\": $FUTURE}, \"seven_day\": null, \"updated_at\": $AT}"

# a broken 5-hour entry must not hide a valid, blocking 7-day entry
write_state 99 soon 99 "$FUTURE_2"
assert_denied "malformed 5-hour does not mask a blocking 7-day" "7-day window at 99%"

# a file that is whole (or gone) at the second look was only being replaced
rm -f "$WARNED"
write_state 33 "$FUTURE" 20 "$FUTURE_2"
cp "$STATE" "$TEST_TMP/good.json"
echo '{"five_h' > "$STATE"
DURING_SLEEP=$TEST_TMP/good.json
export DURING_SLEEP STATE
run_as agent-a
assert_eq "repaired at the second look: no notice" "" "$OUT"
echo '{"five_h' > "$STATE"
DURING_SLEEP=delete
run_as agent-a
assert_eq "gone at the second look: no notice" "" "$OUT"
assert_no_file "no marker after a false alarm" "$WARNED"
unset DURING_SLEEP

write_state 96 "$FUTURE" 20 "$FUTURE_2" "$(ago 4200)"
assert_denied "stale and over the threshold still blocks" "5-hour window at 96%"

# ── the guard does not modify state ──────────────────────────────────────────
write_state 99 "$FUTURE" 10 "$FUTURE_2"
before=$(cat "$HOME/.claude/rate-limit-state.json")
run_guard PreToolUse Bash
assert_eq "state file untouched" "$before" "$(cat "$HOME/.claude/rate-limit-state.json")"
assert_no_file "no lock file created" "$HOME/.claude/rate-limit-wait.lock"

finish "test_guard"
