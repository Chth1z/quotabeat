#!/usr/bin/env bash
# quotabeat: stops long or unattended Claude Code work at a mark below the plan's 5-hour and weekly usage limits,
# wakes it to go on once the window resets, and keeps its prompt cache warm while it waits. Offline: the usage comes
# from the headers of Claude Code's own API responses, as its debug log keeps them. One script, by role:
#
#   arm [args]  the !`...` line of SKILL.md, run when /quotabeat is invoked: this session's marks and heartbeats
#   hook        the skill's hooks, by event:
#                 PostToolUse       at a mark, tells Claude to wrap up and end the turn (and upgrade Desktop shield)
#                 Stop              the timer: after a turn told to stop at a mark, waits for the reset and wakes the
#                                   session to go on, with heartbeats through the pause where they cost less than a
#                                   cold cache; after any other turn, IDLE heartbeats, one every BEAT minutes
#                 StopFailure       on rate_limit (429), falls back to waiting for the reset without heartbeats
#                 UserPromptSubmit  synchronous: lets a waiting timer give way on user prompts, and handles
#                                   [quotabeat-cron] shield/wake firings (0-token block when expired/cold/off/early)
#                 SessionEnd        forgets the session
#
# PostToolUse, Stop and StopFailure run in the background (asyncRewake): exit 2 wakes Claude with what the hook wrote
# to stderr. A heartbeat is such a wake-up with nothing to do: its request reads the conversation from the prompt cache
# at a tenth of the price of fresh input, which renews the cache's hour; Claude answers "." and that turn's Stop starts
# the next timer. On Claude Desktop (CLAUDE_CODE_HOST_SESSION_ID set), an adaptive one-shot CronCreate shield holds
# Desktop's "cron" evictionHold so CliGovernor memory-pressure sweeps cannot kill a managed session while idle or
# paused, while Stop still drives low-cost 1-request heartbeats and acts as a deduplicated safety-net wake timer.
#
# Bash 3.2+ and coreutils (Git Bash on Windows). QUOTABEAT_UNIT is the seconds in a minute (the tests shorten it); a
# file <config>/quotabeat/debug makes the hooks log what they do to debug.log beside it.

export LC_ALL=C
shopt -u patsub_replacement 2> /dev/null  # (bash 5.2+: else & in a ${x/a/b} replacement stands for the match)
U=${QUOTABEAT_UNIT:-60}
CFG=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
CFG=${CFG//\\//}
DIR=$CFG/quotabeat
LOGS=$CFG/debug
TTL=$(( 60 * U ))  # the prompt cache lives an hour after its last read
WARM=$(( TTL - 7 * U ))  # surely warm this long after a turn ends: the read came when its last response began, and a
                         # wake-up's request may be slow (a network coming back after sleep)
# Prices in tenths of fresh input, with the 1-hour cache: a heartbeat reads the cached conversation (1); a session that
# comes back to a cold cache writes it all again (20) where a warm one reads it (1).
CACHE_READ=1 CACHE_WRITE=20
SHIELD_MAX_SPAN=$(( 68 * 60 * U ))  # safely under Claude Desktop's 72h single-cron evictionHold cap

BEAT_PROMPT='heartbeat: reply with exactly . and nothing else.'
CRON_SHIELD='[quotabeat-cron] shield check'
CRON_CHECKPOINT='[quotabeat-cron] Weekly pause checkpoint: check usage and reschedule wake-up if not yet reset.'

now() { printf -v NOW '%(%s)T' -1 2> /dev/null || NOW=$(date +%s); }

clock() {  # CLOCK: the epoch $1 as people read it, 04:00 within half a day, Mon 09:00 further off
  local f='%H:%M'
  (( $1 - NOW >= 43200 )) && f='%a %H:%M'
  printf -v CLOCK "%($f)T" "$1" 2> /dev/null || CLOCK=$(date -d "@$1" +"$f" 2> /dev/null || date -r "$1" +"$f")
}

log() {
  [[ -f $DIR/debug ]] || return 0
  local t
  printf -v t '%(%F %T)T' -1 2> /dev/null || t=$(date '+%F %T')
  printf '%s %s %s %s\n' "$t" "$SID" "$$" "$*" >> "$DIR/debug.log"
}

valid_sid() { [[ $1 =~ ^[A-Za-z0-9_.-]+$ && $1 != .* ]]; }

desktop_cron_on() {  # true inside Claude Desktop unless cron scheduling was explicitly disabled
  [[ -n ${CLAUDE_CODE_HOST_SESSION_ID:-} && ${CLAUDE_CODE_DISABLE_CRON:-} != 1 && ${CLAUDE_CODE_DISABLE_CRON:-} != true ]]
}

cron_wake_prompt() {  # CRON_PROMPT for reset wake-up of window(s) $1
  CRON_PROMPT="[quotabeat-cron] The ${1:-paused quota} window has reset: go on with the paused work."
}

cron_call_hint() {  # CRON_HINT: unified CronCreate wording (always reminds ToolSearch in case deferred after /compact)
  CRON_HINT="CronCreate (load via ToolSearch if deferred) with cron \"$1\", recurring: false, durable: false, prompt: \"$2\""
}

cron_delete_hint() {  # CRON_DEL: unified CronDelete wording for comma-joined cron id(s) $1
  local ids=${1//,/, }
  if [[ $1 == *,* ]]; then
    CRON_DEL="cancel old crons $ids with CronDelete"
  else
    CRON_DEL="cancel old cron $ids with CronDelete"
  fi
}

cron_expr() {  # CRON_EXPR ("M H DoM Mon *"), CRON_EPOCH, CRON_CAPPED (0/1) for target epoch $1
  [[ -n ${NOW:-} ]] || now
  local target=$1
  CRON_CAPPED=0
  if (( target > NOW + SHIELD_MAX_SPAN )); then
    target=$(( NOW + SHIELD_MAX_SPAN ))
    CRON_CAPPED=1
  fi
  # Round up to a full wall-clock minute at least 3 minutes in the future (so slow checkpoint + ToolSearch + CronCreate
  # never wraps "M H DoM Mon *" to next year), and skip local :00/:30 where Claude Code's one-shot jitter fires up to
  # 90 seconds early.
  local t=$(( ((target + 59) / 60) * 60 )) m h d mo
  (( t < NOW + 180 )) && t=$(( ((NOW + 180 + 59) / 60) * 60 ))
  while :; do
    if printf -v m '%(%M)T' "$t" 2> /dev/null; then
      printf -v h '%(%H)T' "$t"
      printf -v d '%(%d)T' "$t"
      printf -v mo '%(%m)T' "$t"
    else
      read -r m h d mo < <(date -d "@$t" '+%M %H %d %m' 2> /dev/null || date -r "$t" '+%M %H %d %m')
    fi
    (( 10#$m % 30 == 0 )) || break
    t=$(( t + 60 ))
  done
  CRON_EPOCH=$t
  CRON_EXPR="$(( 10#$m )) $(( 10#$h )) $(( 10#$d )) $(( 10#$mo )) *"
}

ups_block() {  # UserPromptSubmit JSON: drop a stale/expired/early [quotabeat-cron] prompt with 0 API tokens
  local r=$1
  r=${r//\\/\\\\}
  r=${r//\"/\\\"}
  printf '{"decision":"block","reason":"%s","hookSpecificOutput":{"hookEventName":"UserPromptSubmit","suppressOriginalPrompt":true}}\n' "$r"
}

ups_context() {  # UserPromptSubmit JSON: inject guidance into the waking turn
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"%s"}}\n' "$s"
}

# --- usage. Every API response carries the account's usage in its headers: anthropic-ratelimit-unified-5h-utilization
# (0.35 is 35%) and -5h-reset (an epoch), the same for 7d. With ANTHROPIC_LOG=debug the SDK inside Claude Code prints
# each response's headers, and DEBUG_SDK=1 keeps them: a terminal session in <config>/debug/<session>.txt, one line per
# response; the desktop app's sessions, with DEBUG_CLAUDE_AGENT_SDK=1 as well, in <config>/debug/sdk-*.txt, a line per
# header and not always in order. Non-2xx responses (e.g. 429) log "response error (...) {" instead of "response start {".
# Each value is the last of its kind from a complete response block in the log's tail, and a desktop log counts only
# with this session's organization. (claude -p prints the headers to stdout instead: no reading there.)

scan_usage_file() {  # WIN from the last $2 bytes (0 = whole file) of $1; fails if wrong org or no rate-limit headers
  WIN=()
  local f=$1 cap=$2 org=$3 line k v o= u5= r5= u7= r7= ro= ru5= rr5= ru7= rr7=
  local started=$(( cap == 0 ))  # when tail-sliced (cap > 0), ignore orphan headers before the first response boundary
  local pat="response (start|error \([^)]*\)) \{|anthropic-(organization-id|ratelimit-unified-(5h|7d)-(utilization|reset))[\"']?: *[\"'][^\"']*"
  while IFS= read -r line; do
    if [[ $line == "response "* ]]; then
      if (( started )) && [[ $f != */sdk-* || $ro == "$org" ]]; then
        [[ -n $ro ]] && o=$ro
        [[ -n $ru5 ]] && u5=$ru5; [[ -n $rr5 ]] && r5=$rr5
        [[ -n $ru7 ]] && u7=$ru7; [[ -n $rr7 ]] && r7=$rr7
      fi
      started=1
      ro= ru5= rr5= ru7= rr7=
      continue
    fi
    (( started )) || continue
    k=${line%%[\"\']*} v=${line##*[\"\']}
    case $k in
      *organization-id) ro=$v ;;
      *5h-utilization) ru5=$v ;;
      *5h-reset) rr5=$v ;;
      *7d-utilization) ru7=$v ;;
      *7d-reset) rr7=$v ;;
    esac
  done < <( { if (( cap > 0 )); then tail -c "$cap" "$f" 2> /dev/null | grep -oE "$pat"
              else grep -oE "$pat" "$f" 2> /dev/null; fi
              echo "response start {"; } )
  [[ $f == */sdk-* && $o != "$org" ]] && return 1
  window five_hour "$u5" "$r5"
  window seven_day "$u7" "$r7"
  (( ${#WIN[@]} ))
}

read_usage() {  # WIN (window:percent:reset ...) from the newest fresh response this session can see
  WIN=()
  [[ -n ${NOW:-} ]] || now
  local f files=() org=${CLAUDE_CODE_ORGANIZATION_UUID:-} sz cap w r maxr
  if [[ -n ${CLAUDE_CODE_HOST_SESSION_ID:-} && -n $org ]]; then
    # In Claude Desktop, rate-limit headers live in sdk-*.txt while <SID>.txt holds multi-MB non-SDK logs with 0 hits.
    while IFS= read -r f; do files+=("$f"); done < <(ls -t "$LOGS"/sdk-*.txt 2> /dev/null | head -n 10)
    files+=("$LOGS/$SID.txt")
  else
    files=("$LOGS/$SID.txt")
    [[ -n $org ]] && while IFS= read -r f; do files+=("$f"); done < <(ls -t "$LOGS"/sdk-*.txt 2> /dev/null | head -n 10)
  fi
  for f in "${files[@]}"; do
    [[ -r $f ]] || continue
    sz=$(wc -c < "$f" 2> /dev/null)
    sz=$(( ${sz:-0} + 0 ))
    (( sz > 0 )) || continue
    # Start with a fast 128 KB tail; widen progressively when count_tokens/debug bursts push rate-limit headers further back.
    for cap in 131072 1048576 4194304 0; do
      (( cap > 0 && cap >= sz )) && cap=0
      if scan_usage_file "$f" "$cap" "$org"; then
        maxr=0
        for w in "${WIN[@]}"; do
          r=${w##*:}
          (( r > maxr )) && maxr=$r
        done
        (( maxr > NOW - TTL )) && return 0
        WIN=()
        break  # every window in this file expired over an hour ago: don't mask missing data with a stale "0%, 0%"
      fi
      (( cap == 0 )) && break
      if (( cap == 131072 )); then
        grep -q 'anthropic-ratelimit-unified-' "$f" 2> /dev/null || break
        [[ $f != */sdk-* ]] || grep -qF "$org" "$f" 2> /dev/null || break
      fi
    done
  done
  return 1
}

window() {  # WIN += name:percent:reset, from a utilization like 0.35 (the percent rounded down) and an epoch
  [[ $3 =~ ^[0-9]+$ ]] || return 0
  if [[ $2 =~ ^([0-9]+)(\.([0-9]*))?$ ]]; then
    local f=${BASH_REMATCH[3]}00
    WIN+=("$1:$(( 10#${BASH_REMATCH[1]} * 100 + 10#${f:0:2} )):$3")
  elif [[ $2 =~ ^[0-9]+(\.[0-9]*)?[eE]-0*([3-9]|[1-9][0-9]+)$ ]]; then
    WIN+=("$1:0:$3")
  fi
}

over() {  # HITS (window:percent:mark:reset:level ...): windows at or past their mark that haven't reset; level 2
          # once past the middle of the reserve above the mark
  HITS=()
  local w n p r m
  for w in "${WIN[@]}"; do
    n=${w%%:*} r=${w##*:} p=${w#*:} p=${p%%:*}
    case $n in five_hour) m=$M5 ;; seven_day) m=$M7 ;; *) continue ;; esac
    (( m > 0 && r > NOW && p >= m )) || continue
    HITS+=("$n:$p:$m:$r:$(( p >= (m + 100) / 2 ? 2 : 1 ))")
  done
}

name() {  # NAME: what people call a window
  case $1 in five_hour) NAME=5-hour ;; seven_day) NAME=weekly ;; *) NAME=$1 ;; esac
}

describe() {  # DESC: "5h 6% (04:00), 7d 94% (Mon 09:00)", from WIN
  DESC=
  local w n p r
  for w in "${WIN[@]}"; do
    n=${w%%:*} r=${w##*:} p=${w#*:} p=${p%%:*}
    case $n in five_hour) n=5h ;; seven_day) n=7d ;; esac
    if (( r > NOW )); then clock "$r"; DESC+="${DESC:+, }$n $p% ($CLOCK)"; else DESC+="${DESC:+, }$n 0%"; fi
  done
}

context_tokens() {  # CTX: this session's context size ("511k tokens") from its last response's usage in the transcript
  CTX=
  local f u i=0 c=0 r=0 total
  local upat='"usage":\{([^{}]|\{[^{}]*\})*\}'
  for f in "$CFG"/projects/*/"$SID".jsonl; do
    [[ -r $f ]] || continue
    u=$(tail -c 400000 "$f" | grep -oE "$upat" | tail -n 1)
    [[ -n $u ]] || u=$(tail -c 2097152 "$f" | grep -oE "$upat" | tail -n 1)
    [[ $u =~ \"input_tokens\":([0-9]+) ]] && i=${BASH_REMATCH[1]}
    [[ $u =~ \"cache_creation_input_tokens\":([0-9]+) ]] && c=${BASH_REMATCH[1]}
    [[ $u =~ \"cache_read_input_tokens\":([0-9]+) ]] && r=${BASH_REMATCH[1]}
    total=$(( i + c + r ))
    (( total > 0 )) || continue
    if (( total >= 1000 )); then CTX="$(( (total + 500) / 1000 ))k tokens"; else CTX="$total tokens"; fi
    return 0
  done
  return 1
}

parse_qb_crons() {  # FOUND_ALL_CRONS (comma-joined), FOUND_WAKE_CRON, FOUND_SHIELD_CRON, HAS_CRONS_FIELD from Stop $IN
  FOUND_ALL_CRONS= FOUND_WAKE_CRON= FOUND_SHIELD_CRON= HAS_CRONS_FIELD=0
  [[ $IN == *'"session_crons":['* ]] || return 0
  HAS_CRONS_FIELD=1
  local sc=${IN##*'"session_crons":['} id pr
  [[ $sc == ']'* ]] && return 0
  # Match Claude Code's session_crons item schema directly (immune to "}]" or quotes inside unrelated user cron prompts).
  local pat='"id":"([^"]+)","schedule":"[^"]*","recurring":(true|false),"prompt":"(\[quotabeat-cron\][^"]*)"'
  while [[ $sc =~ $pat ]]; do
    id=${BASH_REMATCH[1]}
    pr=${BASH_REMATCH[3]}
    sc=${sc#*"${BASH_REMATCH[0]}"}
    FOUND_ALL_CRONS+="${FOUND_ALL_CRONS:+,}$id"
    if [[ $pr == "$CRON_SHIELD" ]]; then
      FOUND_SHIELD_CRON=$id
    else
      FOUND_WAKE_CRON=$id
    fi
  done
}

# --- a session's state, one line: m5 m7 beat idle active since gen wake armed noticed cron_id cron_at last_act.
# No file: not armed. (Old 10-field files are accepted; the trailing 3 fields default to - 0 0.)
#   m5 m7 beat idle   the marks (percent, 0 off), minutes between heartbeats (0 off), heartbeats after a stop
#   active since      1 once a real turn ran since the last Stop, -1 from a heartbeat or shield renewal until its own
#                     turn ends; when the last real turn ended: heartbeat k is due at since + k * beat, while k <= idle
#   gen wake          the timer's token (0 none, s<pid> settling during sleep 2, <pid> waiting, -<pid> yielded on
#                     prompt/wake); when a paused session wakes (0 not paused)
#   armed noticed     when it was armed; the notices given, ",five_hour@<reset>:<level>,...", and ",blind" once told
#   cron_id cron_at   live [quotabeat-cron] CronCreate job id(s), comma-joined (- none), and latest scheduled epoch
#   last_act          epoch when the last turn ended (for cold-cache detection in UserPromptSubmit after sleep)

load_state() {
  S=$DIR/$SID
  [[ -r $S ]] || return 1
  CRON_ID=- CRON_AT=0 LAST_ACT=0
  read -r M5 M7 BEAT IDLE ACTIVE SINCE GEN WAKE ARMED NOTICED CRON_ID CRON_AT LAST_ACT < "$S" || [[ -n ${NOTICED:-} ]] || return 1
  [[ -n ${NOTICED:-} ]] || return 1
  : "${CRON_ID:=-}" "${CRON_AT:=0}" "${LAST_ACT:=0}"
}

save_state() {
  [[ -d $DIR ]] || mkdir -p "$DIR"
  printf '%s %s %s %s %s %s %s %s %s %s %s %s %s\n' \
    "$M5" "$M7" "$BEAT" "$IDLE" "$ACTIVE" "$SINCE" "$GEN" "$WAKE" "$ARMED" "$NOTICED" \
    "${CRON_ID:--}" "${CRON_AT:-0}" "${LAST_ACT:-0}" > "$S.$$" && mv -f "$S.$$" "$S" || { rm -f "$S.$$"; return 1; }
}

prune() {  # NOTICED forgets the windows that have reset
  local e r out=- items=()
  IFS=, read -ra items <<< "$NOTICED"
  for e in "${items[@]}"; do
    [[ -z $e || $e == - ]] && continue
    r=${e#*@} r=${r%%:*}
    [[ $e == *@* ]] && (( r <= NOW )) && continue
    out+=",$e"
  done
  NOTICED=$out
}

# --- arm: /quotabeat [5-hour mark] [weekly mark] [5h=N] [week=N] [beat=minutes] [idle=count], N or off; or stop

NO_READING="Claude Code's debug log has no rate-limit headers for this session (they need ANTHROPIC_LOG=debug and DEBUG_SDK=1, in the desktop app also DEBUG_CLAUDE_AGENT_SDK=1, set before Claude Code starts; claude -p prints them to stdout instead)"

arm() {
  SID=${CLAUDE_CODE_SESSION_ID:-}
  if [[ -z $SID ]] || ! valid_sid "$SID"; then
    echo "quotabeat: no valid session id here (CLAUDE_CODE_SESSION_ID), so nothing was armed."
    return 0
  fi
  S=$DIR/$SID
  local prev_m5=0 prev_m7=0 prev_noticed=- prev_cron=- prev_cron_at=0 _b _i _a _s _g _w _ar _la
  if [[ -r $S ]]; then
    read -r prev_m5 prev_m7 _b _i _a _s _g _w _ar prev_noticed prev_cron prev_cron_at _la < "$S" || true
    : "${prev_cron:=-}" "${prev_cron_at:=0}"
  fi
  M5=87 M7=97 BEAT=47 IDLE=7
  local t k v pos=0 off=0 bad=
  shopt -s nocasematch
  for t in "$@"; do
    case $t in
      stop) off=1; continue ;;
      off) (( $# == 1 )) && { off=1; continue; } ;;
    esac
    k= v=${t%\%}
    [[ $v == *=* ]] && k=${v%%=*} v=${v#*=}
    [[ $v == off ]] && v=0
    if [[ -z $v || $v == *[!0-9]* || ${#v} -gt 3 ]]; then bad+=" $t"; continue; fi
    if [[ -z $k ]]; then
      case $(( pos++ )) in 0) k=5h ;; 1) k=week ;; esac
    fi
    case $k in
      5h) M5=$(( 10#$v )) ;;
      7d|week|weekly) M7=$(( 10#$v )) ;;
      beat) BEAT=$(( 10#$v )) ;;
      idle) IDLE=$(( 10#$v )) ;;
      *) bad+=" $t" ;;
    esac
  done
  shopt -u nocasematch
  if (( off )); then
    rm -f "$S"
    local cancel=
    if desktop_cron_on && [[ $prev_cron != - ]]; then
      cron_delete_hint "$prev_cron"
      cancel=" Desktop cleanup: $CRON_DEL."
    fi
    log "arm: off${prev_cron:+ (cron $prev_cron)}"
    echo "quotabeat is off for this session: no stop at a mark, no heartbeat.$cancel"
    return 0
  fi
  (( M5 > 100 )) && M5=100
  (( M7 > 100 )) && M7=100
  (( BEAT && BEAT < 5 )) && BEAT=5
  (( BEAT * U > WARM )) && BEAT=$(( WARM / U ))  # (53) no heartbeat goes out later than that after the last read
  local note= f g
  # A session whose prompt cache lives 5 minutes gains nothing from a heartbeat every 47.
  for f in "$CFG"/projects/*/"$SID".jsonl; do
    [[ -r $f ]] || continue
    g=$(tail -c 400000 "$f" | grep -o '"cache_creation":{[^}]*}' | tail -n 1)
    if [[ $g =~ \"ephemeral_5m_input_tokens\":[1-9] && ! $g =~ \"ephemeral_1h_input_tokens\":[1-9] ]]; then
      BEAT=0 note=" Heartbeat off: this session's prompt cache lasts 5 minutes, a heartbeat can't keep it."
    fi
  done
  now
  # Re-arming after a reload preserves any still-active pause notice unless that mark was raised or turned off.
  local keep=- resume_wake=0 e n r items=()
  IFS=, read -ra items <<< "$prev_noticed"
  for e in "${items[@]}"; do
    [[ $e == *@* ]] || continue
    n=${e%%@*} r=${e#*@} r=${r%%:*}
    [[ $r =~ ^[0-9]+$ ]] && (( r > NOW )) || continue
    case $n in
      five_hour) [[ $prev_m5 =~ ^[0-9]+$ ]] && (( M5 > 0 && M5 <= prev_m5 )) || continue ;;
      seven_day) [[ $prev_m7 =~ ^[0-9]+$ ]] && (( M7 > 0 && M7 <= prev_m7 )) || continue ;;
      *) continue ;;
    esac
    keep+=",$e"
    (( r > resume_wake )) && resume_wake=$r
  done
  CRON_ID=$prev_cron CRON_AT=$prev_cron_at
  local shield_note=
  if desktop_cron_on; then
    local del_old=
    if [[ $prev_cron != - ]]; then
      cron_delete_hint "$prev_cron"
      del_old=" Then $CRON_DEL."
    fi
    if (( resume_wake )); then
      cron_expr $(( resume_wake + U ))
      CRON_AT=$CRON_EPOCH
      cron_wake_prompt "paused quota"
      (( CRON_CAPPED )) && CRON_PROMPT=$CRON_CHECKPOINT
      cron_call_hint "$CRON_EXPR" "$CRON_PROMPT"
      shield_note=" Desktop shield: call $CRON_HINT.$del_old"
    elif (( IDLE > 0 && BEAT > 0 )); then
      cron_expr $(( NOW + IDLE * BEAT * U + 2 * U ))
      CRON_AT=$CRON_EPOCH
      cron_call_hint "$CRON_EXPR" "$CRON_SHIELD"
      shield_note=" Desktop shield: call $CRON_HINT.$del_old"
    elif [[ $prev_cron != - ]]; then
      CRON_AT=0
      cron_delete_hint "$prev_cron"
      shield_note=" Desktop cleanup: $CRON_DEL."
    fi
  fi
  ACTIVE=1 SINCE=0 GEN=0 WAKE=$(( resume_wake ? resume_wake + U : 0 )) ARMED=$NOW NOTICED=$keep LAST_ACT=$NOW
  save_state
  if (( resume_wake )); then
    clock $(( resume_wake + U ))
    note+=" Pause still active: will wake at $CLOCK."
  fi
  local stop="stop at ${M5}% of the 5-hour window and ${M7}% of the weekly"
  (( M5 == 0 )) && stop="stop at ${M7}% of the weekly window (5-hour off)"
  (( M7 == 0 )) && stop="stop at ${M5}% of the 5-hour window (weekly off)"
  (( M5 == 0 && M7 == 0 )) && stop="no stop at a mark"
  local beat="a heartbeat every $BEAT minutes while the session waits: $IDLE after a stop, all the way through a quota pause when that costs less than a cold cache"
  (( IDLE == 0 )) && beat="a heartbeat every $BEAT minutes through a quota pause when that costs less than a cold cache, none after other stops"
  (( BEAT == 0 )) && beat="no heartbeats"
  local usage
  if read_usage; then
    describe
    usage="Usage now: $DESC."
  elif [[ ${ANTHROPIC_LOG:-} == debug && -n ${DEBUG_SDK:-}${DEBUG:-} &&
          ( -z ${CLAUDE_CODE_HOST_SESSION_ID:-} || -n ${DEBUG_CLAUDE_AGENT_SDK:-} ) ]]; then
    usage="No usage reading yet: waiting for this session's first response (claude -p prints headers to stdout instead)."
  else
    usage="No usage reading yet: $NO_READING, so nothing stops this session at a mark until they come."
  fi
  local rw=
  (( resume_wake )) && rw=" (resume wake $(( resume_wake + U )))"
  log "arm: $M5 $M7 $BEAT $IDLE | $usage$rw${shield_note:+ | shield}"
  echo "quotabeat on: $stop; $beat. $usage$note$shield_note${bad:+ Ignored:$bad.}"
}

# --- hooks

post() {  # PostToolUse, in the background: the notice at a mark
  load_state || return 0
  local msg= changed=0 h n p m r l key until=0 tool= pause_names=
  [[ $IN =~ \"tool_name\":\"([^\"]+)\" ]] && tool=${BASH_REMATCH[1]}
  # During a shield-renewal/checkpoint turn (ACTIVE < 0), CronCreate/CronDelete/ToolSearch must not reset SINCE.
  if (( ACTIVE < 0 )) && [[ $tool == CronCreate || $tool == CronDelete || $tool == ToolSearch ]]; then
    :
  else
    (( ACTIVE > 0 )) || ACTIVE=1 changed=1  # a tool ran: a real turn
  fi
  now
  if ! read_usage && (( NOW - ARMED >= 2 * U )) && [[ $NOTICED != *,blind* ]]; then
    NOTICED+=,blind changed=1
    msg="No usage reading: $NO_READING, so nothing stops this session at a mark. Tell the user in one line."
  fi
  over
  for h in "${HITS[@]}"; do
    n=${h%%:*} h=${h#*:} p=${h%%:*} h=${h#*:} m=${h%%:*} h=${h#*:} r=${h%%:*} l=${h##*:}
    key=$n@$r:$l
    [[ ,$NOTICED, == *",$key,"* ]] && continue
    NOTICED+=,$key changed=1
    name "$n"
    [[ " $pause_names " == *" $NAME "* ]] || pause_names+="${pause_names:+ and }$NAME"
    (( r > until )) && until=$r
    if (( l == 1 )); then
      msg+="${msg:+ }The $NAME usage is $p%, at its $m% mark."
    else
      msg+="${msg:+ }The $NAME usage is $p%, well past its $m% mark: end the turn now."
    fi
  done
  if (( until )); then
    clock $(( until + U ))
    msg+=" Finish or checkpoint the step at hand, note what comes next, and end the turn without waiting yourself: the session wakes by itself at $CLOCK, after the reset."
    if desktop_cron_on; then
      cron_expr $(( until + U ))
      CRON_AT=$CRON_EPOCH changed=1
      cron_wake_prompt "$pause_names"
      (( CRON_CAPPED )) && CRON_PROMPT=$CRON_CHECKPOINT
      cron_call_hint "$CRON_EXPR" "$CRON_PROMPT"
      msg+=" Before ending the turn, schedule (unless already scheduled for this reset) $CRON_HINT"
      if [[ $CRON_ID != - ]]; then
        cron_delete_hint "$CRON_ID"
        msg+=" and $CRON_DEL."
      else
        msg+=", and cancel any older [quotabeat-cron] task listed in otherOneShots with CronDelete."
      fi
    fi
    if (( BEAT )); then
      local need=$(( (until + U - NOW - WARM + BEAT * U - 1) / (BEAT * U) ))
      if (( need * CACHE_READ >= CACHE_WRITE - CACHE_READ )); then
        context_tokens
        msg+=" No heartbeats will run during this wait ($need beats would cost more than a cold cache); briefly tell the user${CTX:+ that the context is at ~$CTX} and ask whether they want to /compact."
      fi
    fi
  fi
  if [[ -n $msg ]]; then
    printf '%s\n' "$msg" >&3 || { log "parent gone"; return 0; }
    (( changed )) && { prune; save_state; }
    log "notice: $msg"
    return 2
  fi
  (( changed )) && { prune; save_state; }
  return 0
}

wait_loop() {  # shared timer loop: $1=t (turn end), $2=wake (0 if idle), $3=next, $4=names, $5=wake_target (fallback or wake)
  local t=$1 wake=$2 next=$3 names=$4 wake_target=$5
  while :; do
    # A minute at most per sleep, then look at the clock (sleep may not count machine sleep) and our own turn.
    while now; (( NOW < next )); do
      sleep $(( next - NOW < U ? next - NOW : U ))
      load_state || { log "disarmed"; return 0; }
      [[ $GEN == "$$" ]] || { log "gave way"; return 0; }  # a newer turn's timer, or the user/cron woke
    done
    load_state || { log "disarmed"; return 0; }
    [[ $GEN == "$$" ]] || { log "gave way"; return 0; }
    if (( wake && next == wake_target )); then
      local wmsg="The $names window has reset: go on with the paused work." new_at=0
      if desktop_cron_on && (( IDLE > 0 && BEAT > 0 )); then
        cron_expr $(( NOW + IDLE * BEAT * U + 2 * U ))
        new_at=$CRON_EPOCH
        cron_call_hint "$CRON_EXPR" "$CRON_SHIELD"
        wmsg+=" Also schedule a fresh Desktop shield via $CRON_HINT so the session stays protected after this work."
      fi
      printf '%s\n' "$wmsg" >&3 || { log "parent gone"; return 0; }
      ACTIVE=1 WAKE=0 CRON_ID=- CRON_AT=$new_at
      prune
      save_state
      log "wake-up"
      return 2
    fi
    if (( NOW - t <= WARM )); then
      printf '%s\n' "$BEAT_PROMPT" >&3 || { log "parent gone"; return 0; }
      ACTIVE=-1
      save_state
      log "heartbeat"
      return 2
    fi
    # The machine slept past the time the cache is surely warm: a heartbeat now might only pay to write it again.
    log "cache may be cold"
    (( wake )) || return 0
    next=$wake_target
  done
}

stop() {  # Stop, in the background: the timer
  load_state || return 0
  now
  local t=$NOW armed0=$ARMED h e n r l told=0 wake=0 next=0 wake_target=0 need k names= items=()
  # Claim the settle token before sleep 2 (without touching ACTIVE, so a late CronCreate PostToolUse still sees
  # ACTIVE=-1 during shield renewal, and any newer Stop/UserPromptSubmit/arm deterministically supersedes older Stop).
  GEN="s$$"
  save_state
  sleep 2  # the turn's last tool's PostToolUse lands first
  load_state || return 0
  [[ $GEN == "s$$" && $ARMED == "$armed0" ]] || { log "gave way"; return 0; }
  now
  (( ACTIVE > 0 )) && SINCE=$t  # a real turn ended: the heartbeats after a stop count from here
  ACTIVE=0
  LAST_ACT=$t
  parse_qb_crons
  if [[ -n $FOUND_ALL_CRONS ]]; then
    CRON_ID=$FOUND_ALL_CRONS
  elif (( HAS_CRONS_FIELD )); then
    CRON_ID=- CRON_AT=0
  fi
  read_usage
  over
  prune
  for h in "${HITS[@]}"; do
    n=${h%%:*} r=${h#*:*:*:} l=${r#*:} r=${r%%:*}
    [[ ,$NOTICED, == *",$n@"* ]] && told=1
    (( r > wake )) && wake=$r
    name "$n"
    [[ " $names " == *" $NAME "* ]] || names+="${names:+ and }$NAME"
  done
  # A window already noticed and not yet reset keeps its pause even if read_usage momentarily misses a fresh header.
  IFS=, read -ra items <<< "$NOTICED"
  for e in "${items[@]}"; do
    [[ $e == *@* ]] || continue
    n=${e%%@*} r=${e#*@} r=${r%%:*}
    case $n in five_hour) (( M5 > 0 )) || continue ;; seven_day) (( M7 > 0 )) || continue ;; *) continue ;; esac
    [[ $r =~ ^[0-9]+$ ]] && (( r > NOW )) || continue
    told=1
    (( r > wake )) && wake=$r
    name "$n"
    [[ " $names " == *" $NAME "* ]] || names+="${names:+ and }$NAME"
  done
  if (( told )); then
    for h in "${HITS[@]}"; do
      n=${h%%:*} r=${h#*:*:*:} l=${r#*:} r=${r%%:*}
      [[ ,$NOTICED, == *",$n@$r:$l,"* ]] || NOTICED+=,$n@$r:$l
    done
    # Told to stop at a mark: wake a minute after the reset (the later one, with two windows at their marks). When a
    # verified [quotabeat-cron] wake job is active in session_crons, it fires on time and Stop waits at wake+3m as a
    # deduplicated safety net; otherwise Stop wakes at wake directly.
    wake=$(( wake + U ))
    wake_target=$wake
    if [[ -n $FOUND_WAKE_CRON ]]; then
      wake_target=$(( wake + 3 * U ))
      (( CRON_AT > wake && CRON_AT + 2 * U > wake_target )) && wake_target=$(( CRON_AT + 2 * U ))
    elif (( HAS_CRONS_FIELD && CRON_AT >= wake )); then
      # post() wrote CRON_AT optimistically, but no wake cron was actually created (e.g. refused/skipped): clear it.
      CRON_AT=0
    fi
    next=$wake_target
    if (( BEAT )); then
      need=$(( (wake - t - WARM + BEAT * U - 1) / (BEAT * U) ))  # rounded up; 0 or less: the cache outlasts the pause
      (( need > 0 && need * CACHE_READ < CACHE_WRITE - CACHE_READ )) && next=$(( t + BEAT * U ))
    fi
  else
    wake=0
    if (( BEAT )); then  # heartbeat k after the last real stop is due at SINCE + k * BEAT: the time gone is the count
      k=$(( (t - SINCE) / (BEAT * U) + 1 ))
      (( k <= IDLE )) && next=$(( SINCE + k * BEAT * U ))
    fi
  fi
  WAKE=$wake GEN=0
  (( next )) && GEN=$$
  save_state
  log "stop: since $SINCE, wake $wake, target $wake_target, next $next, cron $CRON_ID"
  (( next )) || return 0
  wait_loop "$t" "$wake" "$next" "$names" "$wake_target"
}

stop_failure() {  # StopFailure (matcher: rate_limit), in the background: rescue unexpected 429s without heartbeats
  load_state || return 0
  local armed0=$ARMED
  # Claim settle token and wait 2s so Desktop's async sdk-*.txt log flushes the 429 response headers before read_usage.
  GEN="s$$"
  save_state
  sleep 2
  load_state || return 0
  [[ $GEN == "s$$" && $ARMED == "$armed0" ]] || { log "gave way"; return 0; }
  now
  read_usage
  prune
  local w n p r m wake=0 wake_target=0 names= e items=()
  for w in "${WIN[@]}"; do
    n=${w%%:*} r=${w##*:} p=${w#*:} p=${p%%:*}
    (( r > NOW )) || continue
    case $n in five_hour) m=$M5 ;; seven_day) m=$M7 ;; *) continue ;; esac
    # On an actual 429, rescue any window at >=100% (even if its early mark was off), or enabled window at/near its mark.
    if (( p >= 100 )) || (( m > 0 && (p >= m || p >= 95) )); then
      (( r > wake )) && wake=$r
      name "$n"
      [[ " $names " == *" $NAME "* ]] || names+="${names:+ and }$NAME"
      [[ ,$NOTICED, == *",$n@$r:"* ]] || NOTICED+=,$n@$r:2
    fi
  done
  if (( wake == 0 )); then
    IFS=, read -ra items <<< "$NOTICED"
    for e in "${items[@]}"; do
      [[ $e == *@* ]] || continue
      n=${e%%@*} r=${e#*@} r=${r%%:*}
      [[ $r =~ ^[0-9]+$ ]] && (( r > NOW )) || continue
      (( r > wake )) && wake=$r
      name "$n"
      [[ " $names " == *" $NAME "* ]] || names+="${names:+ and }$NAME"
    done
  fi
  if (( wake == 0 )); then
    GEN=0
    save_state
    log "stop_failure: no future reset found"
    return 0
  fi
  wake=$(( wake + U ))
  wake_target=$wake
  # Only defer to a wake cron targeting this reset (within 5 real minutes), never to a distant idle shield check.
  local wall_m=$(( U > 60 ? U : 60 ))
  if [[ $CRON_ID != - ]] && (( CRON_AT >= wake && CRON_AT <= wake + 5 * wall_m )); then
    wake_target=$(( CRON_AT + 2 * U ))
  fi
  ACTIVE=0 LAST_ACT=$NOW WAKE=$wake GEN=$$
  save_state
  log "stop_failure: rate_limit rescue wake $wake, target $wake_target (cron $CRON_ID)"
  wait_loop "$NOW" "$wake" "$wake_target" "${names:-quota}" "$wake_target"
}

user_prompt() {  # UserPromptSubmit (synchronous): handle [quotabeat-cron] firings & let timers yield on user input
  local prompt_val= kind=
  [[ $IN =~ \"prompt\":\"([^\"]*)\" ]] && prompt_val=${BASH_REMATCH[1]}
  if [[ $prompt_val == "$CRON_SHIELD" ]]; then
    kind=shield
  elif [[ $prompt_val == "$CRON_CHECKPOINT" ]]; then
    kind=checkpoint
  elif [[ $prompt_val == "[quotabeat-cron] The "*" window has reset: go on with the paused work." ]]; then
    kind=wake
  fi
  if [[ -z $kind ]]; then
    # Normal human prompt, or Desktop handing an asyncRewake heartbeat over as a prompt (ACTIVE < 0).
    if load_state; then
      if (( ACTIVE < 0 )) && [[ $IN == *"[quotabeat] $BEAT_PROMPT"* ]]; then
        ACTIVE=0
      else
        ACTIVE=1 GEN=-$$
      fi
      save_state
    fi
    return 0
  fi
  # One of quotabeat's own [quotabeat-cron] jobs fired.
  if ! load_state; then
    log "cron: disarmed (0-token block)"
    ups_block "quotabeat is off; ignoring stale cron."
    return 0
  fi
  now
  if [[ $kind == shield ]]; then
    # Idle shield check: decide locally whether to block (0 tokens), resume, or renew.
    if (( WAKE > 0 && NOW >= WAKE )); then
      ACTIVE=1 WAKE=0 CRON_ID=- CRON_AT=0 GEN=-$$
      prune
      local rctx="The paused quota window has reset: go on with the paused work."
      if desktop_cron_on && (( IDLE > 0 && BEAT > 0 )); then
        cron_expr $(( NOW + IDLE * BEAT * U + 2 * U ))
        CRON_AT=$CRON_EPOCH
        cron_call_hint "$CRON_EXPR" "$CRON_SHIELD"
        rctx+=" Also schedule a fresh Desktop shield via $CRON_HINT so the session stays protected after this work."
      fi
      save_state
      log "shield: pause reset reached, resuming"
      ups_context "$rctx"
      return 0
    fi
    if (( WAKE > NOW )); then
      if [[ $CRON_ID == *,* ]] && (( CRON_AT >= WAKE )); then
        CRON_ID=${CRON_ID#*,}
        save_state
        log "shield: superseded by wake cron $CRON_AT (0-token block)"
        ups_block "quotabeat: pause wake cron already scheduled."
        return 0
      fi
      # Pause active without a wake cron covering it (e.g. sudden 429 or missed upgrade). If already at 100%, don't 429.
      if read_usage; then
        local w r p blocked_100=0
        for w in "${WIN[@]}"; do
          r=${w##*:} p=${w#*:} p=${p%%:*}
          (( r > NOW && p >= 100 )) && blocked_100=1
        done
        if (( blocked_100 )); then
          log "shield: quota at 100% during pause (0-token block)"
          ups_block "quotabeat: quota at 100%, waiting for reset."
          return 0
        fi
      fi
      cron_expr "$WAKE"
      ACTIVE=-1 CRON_ID=- CRON_AT=$CRON_EPOCH GEN=-$$
      save_state
      cron_wake_prompt "paused quota"
      (( CRON_CAPPED )) && CRON_PROMPT=$CRON_CHECKPOINT
      cron_call_hint "$CRON_EXPR" "$CRON_PROMPT"
      log "shield: upgrade to pause cron $CRON_EPOCH ($CRON_EXPR)"
      ups_context "quotabeat pause shield: call $CRON_HINT, then reply with exactly . and nothing else."
      return 0
    fi
    local anchor=$(( SINCE > 0 ? SINCE : ARMED ))
    local idle_end=$(( anchor + IDLE * BEAT * U ))
    if [[ $CRON_ID == *,* ]] && (( CRON_AT >= idle_end && CRON_AT > NOW + 2 * U )); then
      CRON_ID=${CRON_ID#*,}
      save_state
      log "shield: superseded by newer shield $CRON_AT (0-token block)"
      ups_block "quotabeat: newer shield already scheduled."
      return 0
    fi
    if (( IDLE == 0 || BEAT == 0 || NOW >= idle_end )); then
      CRON_ID=- CRON_AT=0
      save_state
      log "shield: idle window complete (0-token block)"
      ups_block "quotabeat: idle window complete."
      return 0
    fi
    if (( LAST_ACT > 0 && NOW - LAST_ACT > WARM )); then
      CRON_ID=- CRON_AT=0
      save_state
      log "shield: cache may be cold (0-token block)"
      ups_block "quotabeat: prompt cache may be cold after sleep."
      return 0
    fi
    cron_expr $(( idle_end + 2 * U ))
    ACTIVE=-1 CRON_ID=- CRON_AT=$CRON_EPOCH GEN=-$$
    save_state
    cron_call_hint "$CRON_EXPR" "$CRON_SHIELD"
    log "shield: renew until $CRON_EPOCH ($CRON_EXPR)"
    ups_context "quotabeat shield renewal (also refreshes prompt cache): call $CRON_HINT, then reply with exactly . and nothing else."
    return 0
  fi

  # Unified wake / weekly-checkpoint handler: verify pause is still active and no enabled paused window is still
  # unreset (guards multi-window 5h->7d pauses, DST fall-back 1h-early firings, and 68h weekly checkpoints).
  local had_pause=0
  (( WAKE > 0 )) || [[ $NOTICED == *@* ]] && had_pause=1
  if (( ! had_pause )); then
    CRON_ID=- CRON_AT=0
    save_state
    log "wake-cron: already resumed (0-token block)"
    ups_block "quotabeat: pause already cleared."
    return 0
  fi
  read_usage
  over
  prune
  local h e n r w p rem_wake=0 rem_names= blocked_100=0 items=()
  for w in "${WIN[@]}"; do
    r=${w##*:} p=${w#*:} p=${p%%:*}
    (( r > NOW && p >= 100 )) && blocked_100=1
  done
  for h in "${HITS[@]}"; do
    n=${h%%:*} r=${h#*:*:*:} r=${r%%:*}
    (( r > rem_wake )) && rem_wake=$r
    name "$n"
    [[ " $rem_names " == *" $NAME "* ]] || rem_names+="${rem_names:+ and }$NAME"
  done
  IFS=, read -ra items <<< "$NOTICED"
  for e in "${items[@]}"; do
    [[ $e == *@* ]] || continue
    n=${e%%@*} r=${e#*@} r=${r%%:*}
    case $n in five_hour) (( M5 > 0 )) || continue ;; seven_day) (( M7 > 0 )) || continue ;; *) continue ;; esac
    [[ $r =~ ^[0-9]+$ ]] && (( r > NOW )) || continue
    (( r > rem_wake )) && rem_wake=$r
    name "$n"
    [[ " $rem_names " == *" $NAME "* ]] || rem_names+="${rem_names:+ and }$NAME"
  done
  if (( rem_wake > NOW )); then
    # Another later cron already covers this pause (multi-window 5h firing while 7d wake/checkpoint is live): block cleanly.
    if [[ $CRON_ID == *,* ]] && (( CRON_AT > NOW + 2 * U && (CRON_AT >= rem_wake + U || CRON_AT >= NOW + 60 * 60 * U) )); then
      CRON_ID=${CRON_ID#*,}
      save_state
      log "wake-cron: early fire covered by later cron $CRON_AT (0-token block)"
      ups_block "quotabeat: pause still active; later wake cron already scheduled."
      return 0
    fi
    if (( blocked_100 )); then
      log "wake-cron: early fire at 100% quota (0-token block)"
      ups_block "quotabeat: quota at 100%, waiting for reset."
      return 0
    fi
    # Single cron auto-deleted on DST early fire or weekly checkpoint segment: reschedule to rem_wake + U.
    cron_expr $(( rem_wake + U ))
    ACTIVE=-1 WAKE=$(( rem_wake + U )) CRON_ID=- CRON_AT=$CRON_EPOCH GEN=-$$
    save_state
    cron_wake_prompt "$rem_names"
    (( CRON_CAPPED )) && CRON_PROMPT=$CRON_CHECKPOINT
    cron_call_hint "$CRON_EXPR" "$CRON_PROMPT"
    log "checkpoint: still waiting until $(( rem_wake + U )), next cron $CRON_EPOCH ($CRON_EXPR)"
    ups_context "quotabeat pause checkpoint: still waiting for reset. Call $CRON_HINT, then reply with exactly . and nothing else."
    return 0
  fi

  ACTIVE=1 WAKE=0 CRON_ID=- CRON_AT=0 GEN=-$$
  save_state
  log "wake-up (cron)"
  if desktop_cron_on && (( IDLE > 0 && BEAT > 0 )); then
    cron_expr $(( NOW + IDLE * BEAT * U + 2 * U ))
    CRON_AT=$CRON_EPOCH
    save_state
    cron_call_hint "$CRON_EXPR" "$CRON_SHIELD"
    ups_context "The paused window has reset: go on with the paused work. Also schedule a fresh Desktop shield via $CRON_HINT so the session stays protected after this work."
  fi
  return 0
}

hook() {
  trap '' PIPE  # if the parent Claude process was recycled, writing to fd 3 fails cleanly instead of leaving stale state
  exec 3>&2 2> /dev/null  # on exit 2 Claude reads stderr: only the note goes there (fd 3), never a stray error
  IFS= read -r -d '' -n 4096 IN  # session_id, hook_event_name, tool_name come first
  [[ $IN =~ \"session_id\":\"([^\"]+)\" ]] || return 0
  SID=${BASH_REMATCH[1]}
  valid_sid "$SID" || return 0
  [[ $IN =~ \"hook_event_name\":\"([A-Za-z]+)\" ]] || return 0
  local event=${BASH_REMATCH[1]}
  if (( ${#IN} >= 4096 )); then
    case $event in
      Stop|UserPromptSubmit|StopFailure)
        local rest=
        IFS= read -r -d '' rest
        IN+=$rest ;;
      *)
        cat > /dev/null ;;
    esac
  fi
  [[ $event == PostToolUse ]] || log "$event"
  case $event in
    PostToolUse) post ;;
    Stop) stop ;;
    StopFailure) stop_failure ;;
    UserPromptSubmit) user_prompt ;;
    SessionEnd) rm -f "$DIR/$SID" ;;
  esac
}

case ${1:-} in
  arm) shift; arm "$@" ;;
  hook) hook ;;
  *) echo "usage: quotabeat.sh arm [args] | hook" >&2; exit 64 ;;
esac
