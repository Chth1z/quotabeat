#!/usr/bin/env bash
# quotabeat's tests. Each runs quotabeat.sh as Claude Code does (JSON on stdin; exit code, stdout and stderr read
# back) against a config folder of its own, with debug logs written the way Claude Code writes them; QUOTABEAT_UNIT=1
# makes a minute last one second.
#
#   bash tests/run.sh

cd "$(dirname "$0")/.." || exit 1
QB=$PWD/quotabeat.sh
PASS=0 FAIL=0
BEAT_NOTE='heartbeat: reply with exactly . and nothing else.'
RESET_NOTE='The 5-hour window has reset: go on with the paused work.'

cleanup() {
  local p
  for p in $(jobs -p 2> /dev/null); do kill "$p" 2> /dev/null; done
  [[ -n ${T:-} ]] && rm -rf "$T"
}
trap cleanup EXIT

is() { if [[ $2 == "$3" ]]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$3" "$2"; fi; }
has() { if [[ $2 == *"$3"* ]]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL %s\n  want: ...%s...\n  got:  %s\n' "$1" "$3" "$2"; fi; }

setup() {
  [[ -n ${T:-} ]] && rm -rf "$T"
  T=$(mktemp -d)
  export CLAUDE_CONFIG_DIR=$T QUOTABEAT_UNIT=1
  unset CLAUDE_CODE_SESSION_ID CLAUDE_CODE_ORGANIZATION_UUID CLAUDE_CODE_HOST_SESSION_ID CLAUDE_CODE_DISABLE_CRON ANTHROPIC_LOG DEBUG DEBUG_SDK DEBUG_CLAUDE_AGENT_SDK
  mkdir -p "$T/projects/p" "$T/debug"
  TR=$T/projects/p/s1.jsonl
  : > "$TR"
  NOW=$(date +%s)
}
cli_log() {  # cli_log <5h utilization> <5h reset> [<7d utilization> <7d reset>]: a response of terminal session s1, as
             # its debug log keeps it: one line, \n escapes, single quotes
  local n='\n' h="    'anthropic-ratelimit-unified-5h-reset': '$2',${n}    'anthropic-ratelimit-unified-5h-utilization': '$1',${n}"
  [[ -n ${3:-} ]] && h+="    'anthropic-ratelimit-unified-7d-reset': '$4',${n}    'anthropic-ratelimit-unified-7d-utilization': '$3',${n}"
  printf '%s\n' "2026-11-01T09:21:22.473Z [DEBUG] \"console.log: [log_1] response start {${n}  url: 'https://api.anthropic.com/v1/messages?beta=true',${n}  status: 200,${n}  headers: {${n}    'anthropic-organization-id': 'org-c',${n}${h}  },${n}  durationMs: 2244${n}}\"" >> "$T/debug/s1.txt"
}
desk_log() {  # desk_log <file> <org> <5h utilization> <5h reset> <7d utilization> <7d reset>: the desktop app's SDK log,
              # a line per header, some out of order the way it writes them
  local p='2026-11-01T09:29:05.324Z Non-JSON stdout:'
  printf '%s\n' "$p [log_2] response start {" "$p   url: \"https://api.anthropic.com/v1/messages?beta=true\"," \
    "$p     \"anthropic-organization-id\": \"$2\"," "$p   headers: {" \
    "$p     \"anthropic-ratelimit-unified-5h-reset\": \"$4\"," "$p     \"anthropic-ratelimit-unified-5h-utilization\": \"$3\"," \
    "$p   durationMs: 4962," "$p     \"anthropic-ratelimit-unified-7d-reset\": \"$6\"," \
    "$p     \"anthropic-ratelimit-unified-7d-utilization\": \"$5\"," "$p   }," "$p }" >> "$T/debug/$1"
}
desk_err_log() {  # desk_err_log <file> <org> <5h util> <5h reset> <7d util> <7d reset>: non-2xx (429) SDK response error
  local p='2026-12-15T06:00:00.000Z Non-JSON stdout:'
  printf '%s\n' "$p [log_e] response error (error; no more retries left) {" "$p   url: \"https://api.anthropic.com/v1/messages?beta=true\"," \
    "$p   status: 429," "$p   headers: {" \
    "$p     \"anthropic-organization-id\": \"$2\"," \
    "$p     \"anthropic-ratelimit-unified-5h-reset\": \"$4\"," "$p     \"anthropic-ratelimit-unified-5h-utilization\": \"$3\"," \
    "$p     \"anthropic-ratelimit-unified-7d-reset\": \"$6\"," "$p     \"anthropic-ratelimit-unified-7d-utilization\": \"$5\"," \
    "$p   }," "$p }" >> "$T/debug/$1"
}
arm() { CLAUDE_CODE_SESSION_ID=s1 bash "$QB" arm "$@"; }
input() { printf '{"session_id":"s1","transcript_path":"%s","cwd":"%s","hook_event_name":"%s"%s}' "$TR" "$T" "$1" "${2:-}"; }
post() {  # a tool ran: the async PostToolUse hook's stderr and exit code
  OUT=$(input PostToolUse ',"tool_name":"Bash","tool_input":{"command":"ls"},"tool_response":{"stdout":"x"}' | bash "$QB" hook 2>&1)
  CODE=$?
}
prompt() { input UserPromptSubmit ',"prompt":"hi"' | bash "$QB" hook; }
hb_prompt() { input UserPromptSubmit ",\"prompt\":\"<task-notification>[quotabeat] $BEAT_NOTE</task-notification>\"" | bash "$QB" hook; }
state() { cat "$T/quotabeat/s1"; }
# 0 m5, 1 m7, 2 beat, 3 idle, 4 active, 5 since, 6 gen, 7 wake, 8 armed, 9 noticed, 10 cron_id, 11 cron_at, 12 last_act
field() { local f; read -ra f < "$T/quotabeat/s1"; echo "${f[$1]}"; }
set_field() { local f; read -ra f < "$T/quotabeat/s1"; f[$1]=$2; echo "${f[*]}" > "$T/quotabeat/s1"; }
stop_bg() {  # the turn ends: its Stop hook runs in the background
  input Stop ',"stop_hook_active":false,"last_assistant_message":"done","background_tasks":[],"session_crons":[]' |
    bash "$QB" hook 2> "$T/stop.err" &
  PID=$!
}
waiter() { for _ in $(seq 1 80); do [[ $(field 6) == "$PID" ]] && return 0; sleep 0.1; done; return 1; }  # its timer waits
fmt_ts() { LC_ALL=C date -d "@$1" +"$2" 2> /dev/null || LC_ALL=C date -r "$1" +"$2"; }
hm() { fmt_ts "$1" '%H:%M'; }
dhm() { fmt_ts "$1" '%a %H:%M'; }

# --- the usage, from Claude Code's debug log

setup
has "no debug log: no reading" "$(arm)" "No usage reading yet: Claude Code's debug log has no rate-limit headers for this session"
has "env set, before the first response: says so without blaming the env" "$(ANTHROPIC_LOG=debug DEBUG_SDK=1 arm)" "No usage reading yet: waiting for this session's first response"
has "CLI with org UUID set still doesn't blame DEBUG_CLAUDE_AGENT_SDK" "$(ANTHROPIC_LOG=debug DEBUG_SDK=1 CLAUDE_CODE_ORGANIZATION_UUID=org-c arm)" "No usage reading yet: waiting for this session's first response"
cli_log 0.235 $((NOW + 3600)) 0.41 $((NOW + 3 * 86400))
has "a terminal session's own log" "$(arm)" "Usage now: 5h 23% ($(hm $((NOW + 3600)))), 7d 41% ($(dhm $((NOW + 3 * 86400))))."
cli_log 0.875 $((NOW + 3600)) 0.42 $((NOW + 3 * 86400))
has "the newest response counts; the percent is rounded down" "$(arm)" "Usage now: 5h 87% ("
cli_log 1 $((NOW + 3600))
has "a window a response doesn't name keeps its last value" "$(arm)" "5h 100% ($(hm $((NOW + 3600)))), 7d 42% ("
cli_log 1e-05 $((NOW + 3600)) 0.42 $((NOW + 3 * 86400))
has "scientific-notation tiny utilization maps to 0% instead of dropping window" "$(arm)" "Usage now: 5h 0% ($(hm $((NOW + 3600)))), 7d 42% ("
printf '%s\n' "'anthropic-ratelimit-unified-5h-utilization': '0.5', 'anthropic-ratelimit-unified-5h-reset': '$((NOW + 3600))'" > "$T/debug/s2.txt"
has "another terminal session's log is not this one's" "$(arm)" "5h 0% ("
setup
export CLAUDE_CODE_ORGANIZATION_UUID=org-d
desk_log sdk-a.txt org-d 0.35 $((NOW + 3600)) 0.3 $((NOW + 86400))
has "the desktop app's log, its lines out of order" "$(arm)" "Usage now: 5h 35% ($(hm $((NOW + 3600)))), 7d 30% ($(dhm $((NOW + 86400))))."
sleep 0.2
desk_log sdk-b.txt org-x 0.9 $((NOW + 3600)) 0.9 $((NOW + 86400))
has "a newer log of another organization doesn't count" "$(arm)" "Usage now: 5h 35% ("
desk_log sdk-a.txt org-x 0.9 $((NOW + 3600)) 0.9 $((NOW + 86400))
has "a response of another organization in the same desktop log doesn't count" "$(arm)" "Usage now: 5h 35% ("
desk_err_log sdk-a.txt org-x 1.0 $((NOW + 3600)) 0.95 $((NOW + 86400))
has "another org's 429 response error (...) does not clobber this org's reading" "$(arm)" "Usage now: 5h 35% ("
desk_err_log sdk-a.txt org-d 1.0 $((NOW + 3600)) 0.55 $((NOW + 86400))
has "this org's 429 response error (...) headers are parsed cleanly" "$(arm)" "Usage now: 5h 100% ($(hm $((NOW + 3600)))), 7d 55% ("
unset CLAUDE_CODE_ORGANIZATION_UUID
has "without this session's organization the desktop logs aren't read" "$(arm)" "No usage reading yet"

# --- progressive tail scan, mid-response boundary safety & stale-log rejection

setup
export CLAUDE_CODE_ORGANIZATION_UUID=org-d
desk_log sdk-old.txt org-d 0.52 $((NOW - 500000)) 0.71 $((NOW - 400000))
sleep 0.2
desk_log sdk-new.txt org-d 0.91 $((NOW + 3600)) 0.51 $((NOW + 86400))
# Append >200 KB of count_tokens responses (org-id present, no rate-limit headers) to push headers past 128 KB
{
  p='2026-11-29T11:57:37.472Z Non-JSON stdout:'
  pad='xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'
  for _ in $(seq 1 600); do
    printf '%s\n' "$p [log_ct] response start {" "$p   url: \"https://api.anthropic.com/v1/messages/count_tokens?beta=true\"," \
      "$p     \"anthropic-organization-id\": \"org-d\"," "$p     \"x-pad\": \"$pad$pad$pad\"," "$p }"
  done
} >> "$T/debug/sdk-new.txt"
has "desktop count_tokens burst (>128 KB) widens tail instead of falling back to stale sdk log" "$(arm)" "Usage now: 5h 91% ($(hm $((NOW + 3600)))), 7d 51% ("

# Mid-response tail slice: tail -c 131072 cuts right between 5h (before cut) and 7d (after cut) -> must widen and read BOTH
setup
{
  printf '%s\n' "2026-12-15T06:00:00Z [DEBUG] [log_1] response start {"
  printf '%s\n' "    'anthropic-ratelimit-unified-5h-utilization': '0.91',"
  printf '%s\n' "    'anthropic-ratelimit-unified-5h-reset': '$((NOW + 3600))',"
  printf '    x-pad-before-cut: %05000d\n' 0
  printf '%s\n' "    'anthropic-ratelimit-unified-7d-utilization': '0.30',"
  printf '%s\n' "    'anthropic-ratelimit-unified-7d-reset': '$((NOW + 86400))',"
  printf '%s\n' "}"
  # Exactly 131000 bytes of non-response trailing debug noise puts 7d inside 128 KB and 5h outside 128 KB
  printf '2026-12-15T06:00:01Z [DEBUG] %0130950d\n' 0
} > "$T/debug/s1.txt"
has "tail -c 131072 mid-response slice ignores partial orphan head and widens to read both windows" "$(arm)" "Usage now: 5h 91% ($(hm $((NOW + 3600)))), 7d 30% ("

setup
export CLAUDE_CODE_ORGANIZATION_UUID=org-d
desk_log sdk-stale.txt org-d 0.52 $((NOW - 500000)) 0.71 $((NOW - 400000))
sleep 0.2
printf '2026-11-29T11:57:37Z Non-JSON stdout: [log_ct] response start {\n  "anthropic-organization-id": "org-d",\n}\n' > "$T/debug/sdk-cur.txt"
has "all-expired old sdk log is ignored instead of faking 5h 0%, 7d 0%" "$(ANTHROPIC_LOG=debug DEBUG_SDK=1 DEBUG_CLAUDE_AGENT_SDK=1 arm)" "No usage reading yet: waiting for this session's first response"
desk_log sdk-cur.txt org-d 0.52 $((NOW - 10)) 0.71 $((NOW - 10))
has "freshly reset windows (within TTL) still report 0%" "$(arm)" "Usage now: 5h 0%, 7d 0%."
unset CLAUDE_CODE_ORGANIZATION_UUID

setup
cli_log 0.44 $((NOW + 3600)) 0.62 $((NOW + 86400))
printf '2026-11-29T11:57:37Z [DEBUG] %0200000d\n' 0 >> "$T/debug/s1.txt"
has "terminal log widens past 128 KB of trailing debug noise" "$(arm)" "Usage now: 5h 44% ($(hm $((NOW + 3600)))), 7d 62% ("

# --- arming

setup
cli_log 0.06 $((NOW + 3600)) 0.94 $((NOW + 86400))
has "arm: defaults" "$(arm)" "quotabeat on: stop at 87% of the 5-hour window and 97% of the weekly; a heartbeat every 47 minutes while the session waits: 7 after a stop, all the way through a quota pause when that costs less than a cold cache. Usage now: 5h 6%"
is "arm: state" "$(state)" "87 97 47 7 1 0 0 0 $(field 8) - - 0 $(field 8)"
arm 80 90 > /dev/null; is "arm: two numbers" "$(field 0) $(field 1)" "80 90"
arm 85% > /dev/null; is "arm: one number, a percent sign" "$(field 0) $(field 1)" "85 97"
arm 85 off > /dev/null; is "arm: positional off disables weekly instead of disarming" "$(field 0) $(field 1)" "85 0"
arm off 95 > /dev/null; is "arm: positional off disables 5h instead of disarming" "$(field 0) $(field 1)" "0 95"
arm 7d=92 > /dev/null; is "arm: 7d= alias sets weekly mark" "$(field 1)" "92"
arm weekly=91 > /dev/null; is "arm: weekly= alias sets weekly mark" "$(field 1)" "91"
arm week=off Beat=30 IDLE=3 > /dev/null; is "arm: key=value, any case" "$(field 0) $(field 1) $(field 2) $(field 3)" "87 0 30 3"
arm beat=2 > /dev/null; is "arm: beat floor" "$(field 2)" "5"
arm beat=90 > /dev/null; is "arm: beat ceiling, the time the cache is surely warm" "$(field 2)" "53"
arm 5h=150 > /dev/null; is "arm: a mark tops out at 100" "$(field 0)" "100"
has "arm: words it doesn't know are named" "$(arm 85 bogus x=1 90 70)" "Ignored: bogus x=1 70."
has "arm: idle=off" "$(arm idle=off)" "none after other stops"
has "arm: beat=off" "$(arm beat=off)" "; no heartbeats."
has "arm: solo off still disarms" "$(arm off)" "quotabeat is off for this session"
arm > /dev/null
has "arm: stop" "$(arm stop)" "quotabeat is off for this session"
[[ -e $T/quotabeat/s1 ]]; is "arm: stop forgets the session" "$?" "1"
has "arm: no session id" "$(bash "$QB" arm)" "nothing was armed"
has "arm: rejects path-traversal session id" "$(CLAUDE_CODE_SESSION_ID='../escape' bash "$QB" arm)" "nothing was armed"
printf '{"type":"assistant","message":{"usage":{"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":900}}}}\n' > "$TR"
has "arm: a 5-minute cache gets no heartbeat" "$(arm)" "Heartbeat off: this session's prompt cache lasts 5 minutes"
is "arm: 5-minute cache state" "$(field 2)" "0"

# --- the mark notice (PostToolUse)

setup
cli_log 0.5 $((NOW + 3600)) 0.5 $((NOW + 86400))
arm > /dev/null
post; is "below the marks: nothing" "$CODE:$OUT" "0:"
set_field 4 0; post; is "a tool marks a real turn" "$(field 4)" "1"
cli_log 0.869 $((NOW + 3600)) 0.5 $((NOW + 86400))
post; is "86.9% is not yet at an 87% mark" "$CODE:$OUT" "0:"
cli_log 0.88 $((NOW + 300)) 0.5 $((NOW + 86400))
post; is "at the 5-hour mark: exit 2" "$CODE" "2"
has "at the 5-hour mark: the notice" "$OUT" "The 5-hour usage is 88%, at its 87% mark."
has "at the 5-hour mark: what to do" "$OUT" "and end the turn without waiting yourself: the session wakes by itself at $(hm $((NOW + 301))), after the reset."
[[ $OUT == *"No heartbeats"* ]]; is "a pause cheap enough to bridge doesn't warn that heartbeats are skipped" "$?" "1"
post; is "the notice comes once" "$CODE:$OUT" "0:"
cli_log 0.94 $((NOW + 300)) 0.5 $((NOW + 86400))
post; has "past the middle of the reserve: again, firmer" "$OUT" "well past its 87% mark: end the turn now"
# Include nested output_tokens_details BEFORE cache_read_input_tokens to verify nested-brace regex
printf '{"type":"assistant","message":{"usage":{"input_tokens":3,"output_tokens_details":{"reasoning_tokens":12},"cache_creation":{"ephemeral_1h_input_tokens":780},"cache_creation_input_tokens":780,"cache_read_input_tokens":510000,"output_tokens":90}}}\n' > "$TR"
cli_log 0.97 $((NOW + 300)) 0.97 $((NOW + 86400))
post; has "the weekly mark" "$OUT" "The weekly usage is 97%, at its 97% mark"
has "when heartbeats through the pause would cost more than a cold cache: tells the user context size and asks about /compact" "$OUT" "No heartbeats will run during this wait ("
has "includes the rounded context token size past nested braces in usage" "$OUT" "that the context is at ~511k tokens and ask whether they want to /compact."
arm stop > /dev/null; cli_log 0.99 $((NOW + 3600))
post; is "disarmed: nothing" "$CODE:$OUT" "0:"
setup
arm > /dev/null
post; is "no reading, just armed: nothing yet" "$CODE:$OUT" "0:"
sleep 2.2
post; has "no reading after two minutes: said once" "$OUT" "No usage reading: Claude Code's debug log has no rate-limit headers"
post; is "and only once" "$CODE:$OUT" "0:"

# --- Stop: heartbeats after a stop, counted by the time since it

setup
cli_log 0.1 $((NOW + 3600))
arm beat=3 idle=2 > /dev/null
stop_bg; wait $PID; CODE=$?
is "after a stop: a heartbeat one interval later" "$CODE:$(cat "$T/stop.err")" "2:$BEAT_NOTE"
is "the stop is where the count starts; the timer marks its heartbeat" "$(field 4):$(( $(field 5) >= NOW ))" "-1:1"
hb_prompt
is "the heartbeat's own wake-up, handed over as a prompt (the desktop app), is no real turn" "$(field 4)" "0"
stop_bg; wait $PID; CODE=$?
is "the heartbeat's own turn: the next, due two intervals after the stop" "$CODE:$(cat "$T/stop.err")" "2:$BEAT_NOTE"
stop_bg; wait $PID; CODE=$?
is "idle=2: then the cache is let go (also with no prompt for the wake-up)" "$CODE:$(field 6):$(field 4)" "0:0:0"
post; is "a tool marks a real turn" "$(field 4)" "1"
stop_bg; wait $PID; CODE=$?
is "after a real turn they count from its stop again" "$CODE" "2"
set_field 4 -1; prompt; is "a real human prompt while ACTIVE=-1 marks ACTIVE=1 and negates GEN" "$(field 4):$(( $(field 6) < 0 ))" "1:1"
set_field 4 0; prompt; is "a prompt marks a real turn too" "$(field 4)" "1"
arm beat=3 idle=0 > /dev/null
stop_bg; wait $PID; CODE=$?
is "idle=0: no heartbeat after a stop" "$CODE:$(field 6):$(cat "$T/stop.err")" "0:0:"
arm beat=1 > /dev/null
stop_bg; waiter; kill -STOP $PID; sleep 4; kill -CONT $PID; wait $PID; CODE=$?
is "the machine slept a little: the heartbeat goes out late" "$CODE:$(cat "$T/stop.err")" "2:$BEAT_NOTE"
arm beat=1 > /dev/null
stop_bg; waiter; kill -STOP $PID; sleep 57; kill -CONT $PID; wait $PID; CODE=$?
is "the machine slept past the time the cache is surely warm: no heartbeat" "$CODE:$(cat "$T/stop.err")" "0:"

# --- Stop: a pause at a mark

setup
cli_log 0.88 $((NOW + 8))
arm beat=1 > /dev/null
post
stop_bg; wait $PID; CODE=$?
is "told to stop at a mark: wakes after the reset, no heartbeat while the cache outlasts the pause" "$CODE:$(cat "$T/stop.err")" "2:$RESET_NOTE"
is "after the wake-up nothing is pending, and that turn is a real one" "$(field 7):$(field 4)" "0:1"

setup
cli_log 0.88 $((NOW + 65))
arm beat=1 > /dev/null
post
stop_bg; wait $PID; CODE=$?
is "a pause the cache can't outlast, cheap enough to bridge: heartbeats" "$CODE:$(cat "$T/stop.err")" "2:$BEAT_NOTE"
is "and the session stays paused" "$(field 7)" "$((NOW + 66))"

setup
cli_log 0.88 $((NOW + 200))
arm beat=5 > /dev/null
post
stop_bg; waiter
is "a pause whose heartbeats would cost more than a cold cache: it waits for the wake-up" "$(field 7)" "$((NOW + 201))"
sleep 7; kill -0 $PID 2> /dev/null; is "and sends no heartbeat at all" "$?:$(cat "$T/stop.err")" "0:"
kill $PID 2> /dev/null; wait $PID 2> /dev/null

setup
cli_log 0.88 $((NOW + 3600))
arm beat=1 > /dev/null
stop_bg; wait $PID; CODE=$?
is "at a mark but never told (an idle session): heartbeats as after any stop, no wake-up" "$CODE:$(cat "$T/stop.err"):$(field 7)" "2:$BEAT_NOTE:0"

setup
cli_log 0.88 $((NOW + 8))
arm beat=1 > /dev/null
post
rm -f "$T/debug/s1.txt"
stop_bg; wait $PID; CODE=$?
is "told to stop at a mark, then log disappears: Stop still wakes after the reset from NOTICED" "$CODE:$(cat "$T/stop.err")" "2:$RESET_NOTE"

setup
cli_log 0.88 $((NOW + 8))
arm > /dev/null
post
has "re-arming a paused session after reload keeps the active pause" "$(arm beat=1)" "Pause still active: will wake at $(hm $((NOW + 9)))."
is "re-arming a paused session preserves WAKE immediately (before Stop)" "$(field 7)" "$((NOW + 9))"
stop_bg; wait $PID; CODE=$?
is "re-armed paused session still wakes after the reset" "$CODE:$(cat "$T/stop.err")" "2:$RESET_NOTE"

setup
cli_log 0.88 $((NOW + 3600))
arm > /dev/null
post
OUT=$(arm 95)
[[ $OUT == *"Pause still active"* ]]; is "raising the mark on re-arm clears the old pause" "$?" "1"
is "raising the mark resets NOTICED and WAKE" "$(field 9):$(field 7)" "-:0"

# --- a waiting timer gives way & settle-race determinism

setup
cli_log 0.1 $((NOW + 3600))
arm beat=4 > /dev/null  # (long enough for a newer Stop to settle and take over before this one's heartbeat)
for change in newer prompt off end; do
  set_field 4 1
  stop_bg; waiter || is "$change: the timer waits" no yes
  case $change in
    newer) input Stop ',"last_assistant_message":"x"' | bash "$QB" hook 2> /dev/null & NEWER=$! ;;
    prompt) prompt ;;
    off) arm stop > /dev/null ;;
    end) input SessionEnd ',"reason":"clear"' | bash "$QB" hook ;;
  esac
  wait $PID; CODE=$?
  is "$change: the waiting timer gives way quietly" "$CODE:$(cat "$T/stop.err")" "0:"
  [[ $change == newer ]] && { kill $NEWER 2> /dev/null; wait $NEWER 2> /dev/null; }
  [[ $change == end ]] && { [[ -e $T/quotabeat/s1 ]]; is "SessionEnd forgets the session" "$?" "1"; }
  [[ $change == off || $change == end ]] && arm beat=4 > /dev/null
done
stop_bg; waiter; sleep 1.1; post
wait $PID; is "a tool call alone leaves the timer be (the turn's own last PostToolUse may land late)" "$?" "2"
stop_bg; sleep 0.4; prompt
wait $PID; is "a prompt while Stop settles (before the timer starts) makes it give way and keeps the turn active" "$?:$(field 4)" "0:1"

# P0-2a: Stop + late CronCreate PostToolUse overlap during sleep 2 must keep ACTIVE=-1 and NOT reset SINCE
setup
cli_log 0.1 $((NOW + 3600))
arm beat=10 idle=5 > /dev/null
ANCHOR=$((NOW - 20))
set_field 4 -1
set_field 5 "$ANCHOR"
stop_bg
sleep 0.5
input PostToolUse ',"tool_name":"CronCreate","tool_input":{},"tool_response":{}}' | bash "$QB" hook 2> /dev/null
waiter
is "Stop + late CronCreate PostToolUse during sleep 2 preserves SINCE (no infinite shield renewal)" "$(field 5)" "$ANCHOR"
kill $PID 2> /dev/null; wait $PID 2> /dev/null

# P0-2b: Fast Stop #2 starting during Stop #1's sleep 2 must beat older Stop #1
setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
desk_log sdk-desk.txt org-d 0.1 $((NOW + 3600)) 0.1 $((NOW + 86400))
arm beat=10 idle=5 > /dev/null
input Stop ',"stop_hook_active":false,"last_assistant_message":"turn1","background_tasks":[],"session_crons":[]' | bash "$QB" hook 2> "$T/s1.err" &
P1=$!
sleep 0.5
input Stop ',"stop_hook_active":false,"last_assistant_message":"turn2","background_tasks":[],"session_crons":[{"id":"qb-2","schedule":"11 6 30 11 *","recurring":false,"prompt":"[quotabeat-cron] shield check"}]' | bash "$QB" hook 2> "$T/s2.err" &
P2=$!
wait $P1; C1=$?
PID=$P2; waiter
is "older Stop #1 gives way when newer Stop #2 arrives during sleep 2" "$C1:$(field 6):$(field 10)" "0:$P2:qb-2"
kill $P2 2> /dev/null; wait $P2 2> /dev/null

setup
cli_log 0.1 $((NOW + 3600))
arm beat=30 > /dev/null
stop_bg; waiter
T0=$(date +%s)
prompt
wait $PID; CODE=$?
T1=$(date +%s)
is "superseded long timer exits early on next tick instead of waiting full interval" "$CODE:$(( T1 - T0 < 5 ))" "0:1"

setup
cli_log 0.1 $((NOW + 3600))
arm beat=1 > /dev/null
input Stop ',"stop_hook_active":false,"last_assistant_message":"done","background_tasks":[],"session_crons":[]' |
  bash "$QB" hook 2> >(exit 0) &
PID=$!
wait $PID; CODE=$?
is "orphaned timer whose parent pipe closed exits cleanly without setting ACTIVE=-1" "$CODE:$(field 4)" "0:0"

# --- backward compatibility & Desktop fast path

setup
cli_log 0.5 $((NOW + 3600))
mkdir -p "$T/quotabeat"
printf '87 97 47 7 0 0 0 0 %s -\n' "$NOW" > "$T/quotabeat/s1"
post
is "legacy 10-field state file loads cleanly and upgrades to 13 fields" "$CODE:$(field 4):$(field 10):$(field 11)" "0:1:-:0"

setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
cli_log 0.11 $((NOW + 3600))
desk_log sdk-desk.txt org-d 0.77 $((NOW + 3600)) 0.33 $((NOW + 86400))
has "desktop prioritizes sdk-*.txt over <SID>.txt" "$(arm)" "Usage now: 5h 77%"

# --- Desktop managed session shield (CronCreate lifecycle)

setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
desk_log sdk-desk.txt org-d 0.25 $((NOW + 3600)) 0.30 $((NOW + 86400))
OUT=$(arm)
has "desktop arm requests one-shot CronCreate shield" "$OUT" 'Desktop shield: call CronCreate (load via ToolSearch if deferred) with cron "'
has "desktop arm uses [quotabeat-cron] shield check prompt" "$OUT" 'recurring: false, durable: false, prompt: "[quotabeat-cron] shield check"'
[[ $OUT =~ cron\ \"([0-9]+)\  ]] && CM=${BASH_REMATCH[1]} || CM=-1
is "desktop arm shield minute avoids :00/:30 early-jitter slots" "$(( CM >= 0 && CM % 30 != 0 ))" "1"
has "desktop arm with CLAUDE_CODE_DISABLE_CRON=1 skips shield" "$(CLAUDE_CODE_DISABLE_CRON=1 arm)" "Usage now: 5h 25%"
[[ $(CLAUDE_CODE_DISABLE_CRON=1 arm) == *"Desktop shield"* ]]; is "CLAUDE_CODE_DISABLE_CRON=1 emits no shield directive" "$?" "1"
[[ $(arm idle=0) == *"Desktop shield"* ]]; is "desktop arm with idle=0 emits no idle shield" "$?" "1"

# Cancel old shield cron(s) when stopping or switching to idle=0
arm > /dev/null
set_field 10 "cron-idle-1,cron-idle-extra"
has "desktop arm idle=0 cancels all previous shield crons" "$(arm idle=0)" "Desktop cleanup: cancel old crons cron-idle-1, cron-idle-extra with CronDelete."
arm > /dev/null
set_field 10 "cron-idle-2"
has "desktop arm stop cancels previous shield cron" "$(arm stop)" "Desktop cleanup: cancel old cron cron-idle-2 with CronDelete."

# Pause mark hit on Desktop: jitter-free cron, >=180s floor, replaces old idle shield, >68h weekly cap
setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
arm > /dev/null
set_field 10 "cron-idle-9"
# Force reset + 1 to land right on a :00 or :30 minute boundary
BASE_30=$(( ((NOW / 1800) + 2) * 1800 ))
desk_log sdk-desk.txt org-d 0.89 $((BASE_30 - 1)) 0.20 $((NOW + 86400))
post
is "desktop mark hit exits 2" "$CODE" "2"
has "desktop mark hit upgrades to wake CronCreate" "$OUT" 'prompt: "[quotabeat-cron] The 5-hour window has reset: go on with the paused work."'
has "desktop mark hit cancels old idle shield" "$OUT" "cancel old cron cron-idle-9 with CronDelete."
[[ $OUT =~ cron\ \"([0-9]+)\  ]] && CM=${BASH_REMATCH[1]} || CM=-1
is "desktop wake cron skips :00/:30 boundary (0 ms jitter, never early)" "$(( CM >= 0 && CM % 30 != 0 ))" "1"

# P1-2: near-reset pause enforces >=180s floor so CronCreate cannot wrap to next year
setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
arm > /dev/null
desk_log sdk-desk.txt org-d 0.89 $((NOW + 10)) 0.20 $((NOW + 86400))
post
is "near-reset cron_expr enforces >=180s future floor (never wraps to next year)" "$(( $(field 11) >= NOW + 180 ))" "1"

setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
arm > /dev/null
desk_log sdk-desk.txt org-d 0.20 $((NOW + 3600)) 0.98 $((NOW + 400000))
post
has "desktop weekly pause >68h caps cron into checkpoint segment" "$OUT" '[quotabeat-cron] Weekly pause checkpoint: check usage and reschedule wake-up if not yet reset.'
has "desktop re-arm during active pause schedules wake/checkpoint cron" "$(arm)" "Desktop shield: call CronCreate"
has "desktop re-arm during long weekly pause uses checkpoint prompt" "$(arm)" "Weekly pause checkpoint"

# --- Stop >16 KB stdin + session_crons (with "}]" in user prompt + multi-cron) & deduplication

setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
desk_log sdk-desk.txt org-d 0.88 $((NOW + 4)) 0.20 $((NOW + 86400))
arm beat=1 > /dev/null
post
BIG_MSG=$(printf '%025000d' 0)
input Stop ",\"stop_hook_active\":false,\"last_assistant_message\":\"$BIG_MSG\",\"background_tasks\":[],\"session_crons\":[{\"id\":\"user-1\",\"schedule\":\"0 9 * * *\",\"recurring\":true,\"prompt\":\"check [{\\\"ok\\\":true}]\"},{\"id\":\"qb-s1\",\"schedule\":\"11 5 30 11 *\",\"recurring\":false,\"prompt\":\"[quotabeat-cron] shield check\"},{\"id\":\"qb-wake-1\",\"schedule\":\"11 6 30 11 *\",\"recurring\":false,\"prompt\":\"[quotabeat-cron] The 5-hour window has reset: go on with the paused work.\"}]" |
  bash "$QB" hook 2> "$T/stop.err" &
PID=$!
waiter || is "stop with >16KB message and session_crons waits" no yes
is "stop parses all quotabeat crons past 25KB message and user '}]' prompt" "$(field 10)" "qb-s1,qb-wake-1"
# Wait past r5 (NOW + 4) so the reset window has actually expired, then fire wake cron before fallback (wake + 3s)
sleep 2.2
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] The 5-hour window has reset: go on with the paused work.","session_title":"[quotabeat-cron] shield check"' | bash "$QB" hook)
wait $PID; CODE=$?
is "when wake cron fires (even with colliding session_title), Stop safety-net exits without double-waking" "$CODE:$(cat "$T/stop.err")" "0:"
is "wake cron clears WAKE and CRON_ID and marks turn active" "$(field 7):$(field 10):$(field 4)" "0:-:1"
has "wake cron on Desktop injects fresh post-task shield guidance with ToolSearch" "$UPS_OUT" "load via ToolSearch if deferred"

# Graceful fallback on Desktop when session_crons has no [quotabeat-cron]: wakes AND requests fresh Desktop shield
setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
desk_log sdk-desk.txt org-d 0.88 $((NOW + 5)) 0.20 $((NOW + 86400))
arm beat=1 > /dev/null
post
stop_bg; wait $PID; CODE=$?
has "desktop without active wake cron seamlessly falls back to Stop timer" "$(cat "$T/stop.err")" "$RESET_NOTE"
has "desktop fallback wake also requests fresh post-task shield" "$(cat "$T/stop.err")" "schedule a fresh Desktop shield via CronCreate (load via ToolSearch if deferred)"

# --- UserPromptSubmit [quotabeat-cron]: P0-1 multi-window/DST guards, 0-token blocking & adaptive renewal

setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
# Disarmed session blocks exact [quotabeat-cron] prompt with 0 tokens, but NEVER blocks human debug messages
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] shield check"' | bash "$QB" hook)
has "disarmed session blocks stale [quotabeat-cron] with 0 tokens" "$UPS_OUT" '"decision":"block"'
has "block hides original prompt" "$UPS_OUT" '"suppressOriginalPrompt":true'
UPS_HUMAN=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] debug why this fired"' | bash "$QB" hook)
is "human prompt starting with [quotabeat-cron] is NOT blocked" "$UPS_HUMAN" ""

# P0-1a: Multi-window (5h + 7d): 5h cron fires early while 7d pause is still active & covered by qb-7d -> 0-token block, strips qb-5h
desk_log sdk-desk.txt org-d 0.89 $((NOW - 10)) 0.98 $((NOW + 5000))
arm beat=10 idle=5 > /dev/null
set_field 6 "99999"
set_field 7 $((NOW + 5001))
set_field 9 "-,seven_day@$((NOW + 5000)):1"
set_field 10 "qb-5h,qb-7d"
set_field 11 $((NOW + 5060))
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] The 5-hour window has reset: go on with the paused work."' | bash "$QB" hook)
has "early 5h wake cron while 7d cron covers pause blocks with 0 tokens" "$UPS_OUT" '"decision":"block"'
is "early 5h block strips qb-5h to qb-7d and preserves WAKE and GEN" "$(field 10):$(field 7):$(field 6)" "qb-7d:$((NOW + 5001)):99999"

# P0-1b: DST fall-back 1h-early single wake cron (auto-deleted itself!) -> must reschedule instead of 0-token blocking
desk_log sdk-desk.txt org-d 0.89 $((NOW + 3600)) 0.20 $((NOW + 86400))
set_field 7 $((NOW + 3601))
set_field 9 "-,five_hour@$((NOW + 3600)):1"
set_field 10 "qb-dst-only"
set_field 11 $((NOW + 3660))
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] The 5-hour window has reset: go on with the paused work."' | bash "$QB" hook)
has "single early wake cron (DST fall-back) reschedules with ToolSearch instead of losing shield" "$UPS_OUT" 'load via ToolSearch if deferred'
is "DST reschedule marks ACTIVE=-1" "$(field 4)" "-1"

# P0-1c: Early wake/checkpoint cron at 100% quota -> 0-token block without touching WAKE or GEN
desk_log sdk-desk.txt org-d 1.0 $((NOW + 3600)) 0.20 $((NOW + 86400))
set_field 6 "88888"
set_field 7 $((NOW + 3601))
set_field 9 "-,five_hour@$((NOW + 3600)):2"
set_field 10 "qb-100"
set_field 11 $((NOW + 3660))
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] Weekly pause checkpoint: check usage and reschedule wake-up if not yet reset."' | bash "$QB" hook)
has "early checkpoint at 100% quota blocks with 0 tokens" "$UPS_OUT" '"decision":"block"'
is "100% early checkpoint preserves WAKE and GEN" "$(field 7):$(field 6)" "$((NOW + 3601)):88888"

# Idle window complete -> 0-token block
setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
desk_log sdk-desk.txt org-d 0.20 $((NOW + 3600)) 0.20 $((NOW + 86400))
arm beat=5 idle=2 > /dev/null
set_field 5 $((NOW - 20))   # SINCE 20s ago > idle*beat=10s
set_field 10 "cron-done"
set_field 12 $((NOW - 2))   # cache still warm
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] shield check"' | bash "$QB" hook)
has "completed idle window blocks shield check with 0 tokens" "$UPS_OUT" '"decision":"block"'
is "completed idle window clears CRON_ID" "$(field 10)" "-"

# Cold cache after machine sleep -> 0-token block (no 20x cache write)
arm beat=10 idle=5 > /dev/null
set_field 5 $((NOW - 5))
set_field 10 "cron-sleep"
set_field 12 $((NOW - 60))  # > WARM (53s)
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] shield check"' | bash "$QB" hook)
has "cold cache after sleep blocks shield check with 0 tokens" "$UPS_OUT" '"decision":"block"'

# Duplicate idle shield (c1,c2 where c2 covers idle_end) -> 0-token block & strip c1
arm beat=10 idle=5 > /dev/null
set_field 5 $((NOW - 5))
set_field 10 "cron-s1,cron-s2"
set_field 11 $((NOW + 120))
set_field 12 $((NOW - 2))
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] shield check"' | bash "$QB" hook)
has "duplicate older idle shield blocks with 0 tokens" "$UPS_OUT" '"decision":"block"'
is "duplicate shield block strips older id leaving cron-s2" "$(field 10)" "cron-s2"

# Remaining idle beats + warm cache -> renews shield with ToolSearch AND CronCreate PostToolUse keeps ACTIVE=-1
arm beat=10 idle=5 > /dev/null
ANCHOR=$((NOW - 5))
set_field 5 "$ANCHOR"
set_field 10 "cron-mid"
set_field 12 $((NOW - 5))   # warm
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] shield check"' | bash "$QB" hook)
has "remaining idle beats renews shield via additionalContext" "$UPS_OUT" 'quotabeat shield renewal'
has "shield renewal includes ToolSearch hint" "$UPS_OUT" 'load via ToolSearch if deferred'
is "shield renewal marks ACTIVE=-1 so SINCE stays anchored" "$(field 4)" "-1"
input PostToolUse ',"tool_name":"CronCreate","tool_input":{},"tool_response":{}}' | bash "$QB" hook 2> /dev/null
is "PostToolUse for CronCreate during renewal keeps ACTIVE=-1 (no infinite renewal loop)" "$(field 4)" "-1"
input PostToolUse ',"tool_name":"Bash","tool_input":{},"tool_response":{}}' | bash "$QB" hook 2> /dev/null
is "PostToolUse for real tool (Bash) still sets ACTIVE=1" "$(field 4)" "1"

# Shield check during active pause: blocks ONLY when a 2nd cron covers WAKE; upgrades if only shield exists
arm beat=10 idle=5 > /dev/null
set_field 7 $((NOW + 100))
set_field 10 "cron-s1,cron-wake"
set_field 11 $((NOW + 120))
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] shield check"' | bash "$QB" hook)
has "stale shield superseded by wake cron blocks with 0 tokens" "$UPS_OUT" '"decision":"block"'
is "superseded shield decrements CRON_ID to cron-wake" "$(field 10)" "cron-wake"

# Shield check when pause reset already passed -> resumes AND requests fresh post-task shield
set_field 7 $((NOW - 5))
set_field 10 "cron-s1"
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] shield check"' | bash "$QB" hook)
has "shield check after pause reset resumes work" "$UPS_OUT" "The paused quota window has reset: go on with the paused work."
has "shield check resume also requests fresh Desktop shield" "$UPS_OUT" "schedule a fresh Desktop shield via CronCreate (load via ToolSearch if deferred)"

# Stale wake cron firing after pause already cleared -> 0-token block
arm beat=10 idle=5 > /dev/null
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] The 5-hour window has reset: go on with the paused work."' | bash "$QB" hook)
has "stale wake cron after pause cleared blocks with 0 tokens" "$UPS_OUT" '"decision":"block"'

# Weekly pause checkpoint still paused -> renews next checkpoint/wake with ToolSearch
arm beat=10 idle=5 > /dev/null
desk_log sdk-desk.txt org-d 0.20 $((NOW + 3600)) 0.98 $((NOW + 500))
set_field 7 $((NOW + 501))
set_field 9 "-,seven_day@$((NOW + 500)):1"
set_field 10 "cron-cp1"
UPS_OUT=$(input UserPromptSubmit ',"prompt":"[quotabeat-cron] Weekly pause checkpoint: check usage and reschedule wake-up if not yet reset."' | bash "$QB" hook)
has "weekly checkpoint while still paused schedules next wake cron" "$UPS_OUT" 'quotabeat pause checkpoint: still waiting for reset.'
has "weekly checkpoint includes ToolSearch hint" "$UPS_OUT" 'load via ToolSearch if deferred'

# --- StopFailure (rate_limit / 429 rescue: async log settle, 5h=off 100% rescue, distant idle shield safety)

setup
export CLAUDE_CODE_HOST_SESSION_ID=host-1 CLAUDE_CODE_ORGANIZATION_UUID=org-d
arm 5h=off week=97 beat=1 idle=5 > /dev/null
# Simulate distant idle shield CRON_AT = NOW + 5000 (must NOT delay a 6s reset wake!)
set_field 10 "cron-distant-shield"
set_field 11 $((NOW + 5000))
input StopFailure ',"error":"rate_limit","error_details":"429"' | bash "$QB" hook 2> "$T/sf.err" &
PID=$!
# Write 429 response error AFTER StopFailure starts (during its 2s settle window!)
sleep 0.5
desk_err_log sdk-desk.txt org-d 1.0 $((NOW + 6)) 0.4 $((NOW + 86400))
wait $PID; CODE=$?
has "StopFailure settles for async 429 log, rescues 100% even when 5h=off, and ignores distant idle shield" "$(cat "$T/sf.err")" "$RESET_NOTE"
is "StopFailure exits 2 on wake" "$CODE" "2"

rm -rf "$T"
echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
