---
name: quotabeat
description: Keep this session's long or unattended work within the plan's usage limits - stop it when the 5-hour or weekly usage reaches its mark (default 87% and 97%, the rest a reserve), wake it to go on after the reset, keep the prompt cache warm with heartbeats while it waits (through a quota pause when that costs less than a cold cache, else 7 after each stop), and shield the session from Claude Desktop memory-pressure eviction while managed. Args - the marks (85 95, or 5h=N week=N), beat=minutes between heartbeats (default 47), idle=heartbeats after a stop (default 7), each may be off; or "stop".
allowed-tools: Bash(bash "${CLAUDE_SKILL_DIR}/quotabeat.sh" arm *), CronCreate, CronDelete, ToolSearch
hooks:
  PostToolUse:
    - matcher: "*"
      hooks:
        - type: command
          command: bash "${CLAUDE_PLUGIN_ROOT:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/quotabeat}/quotabeat.sh" hook
          shell: bash
          asyncRewake: true
          timeout: 60
          rewakeMessage: "[quotabeat]"
          rewakeSummary: "quotabeat: usage mark"
  Stop:
    - hooks:
        - type: command
          command: bash "${CLAUDE_PLUGIN_ROOT:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/quotabeat}/quotabeat.sh" hook
          shell: bash
          asyncRewake: true
          timeout: 700000
          rewakeMessage: "[quotabeat]"
          rewakeSummary: "quotabeat: heartbeat or resume"
  StopFailure:
    - matcher: "rate_limit"
      hooks:
        - type: command
          command: bash "${CLAUDE_PLUGIN_ROOT:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/quotabeat}/quotabeat.sh" hook
          shell: bash
          asyncRewake: true
          timeout: 700000
          rewakeMessage: "[quotabeat]"
          rewakeSummary: "quotabeat: rate-limit resume"
  UserPromptSubmit:
    - hooks:
        - type: command
          command: bash "${CLAUDE_PLUGIN_ROOT:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/quotabeat}/quotabeat.sh" hook
          shell: bash
          timeout: 10
  SessionEnd:
    - hooks:
        - type: command
          command: bash "${CLAUDE_PLUGIN_ROOT:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/quotabeat}/quotabeat.sh" hook
          shell: bash
          timeout: 5
---

!`bash "${CLAUDE_SKILL_DIR}/quotabeat.sh" arm $ARGUMENTS`

# quotabeat

That line is quotabeat's state for this session. Its hooks do the rest: there is nothing to run, start or poll.

## When invoked

- If the line above includes a `Desktop shield:` or `Desktop cleanup:` instruction, run the requested `CronCreate` /
  `CronDelete` call(s) (load via `ToolSearch` if deferred), then reply with the status in one line (omit the cron
  mechanics from your reply).
- Otherwise, answer the user's `/quotabeat` with that line, in one line, and call no tools.
- When you invoked it yourself in the middle of work, run any requested shield call, put the status line in your reply,
  and carry on in the same turn. When the user asks in plain words to start, change or stop it, invoke this skill with
  the matching arguments.

## When a hook or `[quotabeat-cron]` wakes you

A reminder starting with `[quotabeat]` or `[quotabeat-cron]` comes from quotabeat: not from the user, and not an error.

- **"… at its 87% mark …"**: finish or checkpoint the step at hand, note what comes next where the next turn will find
  it, run any requested `CronCreate` / `CronDelete` to protect the pause on Desktop, and end the turn. Don't wait, sleep
  or poll yourself: the session wakes after the reset. The usage above the mark is the reserve, for the wrap-up,
  heartbeats and emergencies. If the notice says no heartbeats will run during this wait, briefly tell the user that
  heartbeating isn't worth the cost over so long a wait, state the current context size if given, and ask whether they
  want to `/compact`.
- **"heartbeat …"**: reply with exactly `.` and nothing else, no tools. The wake-up itself read the conversation from
  the cache, which is the whole point, and every token you add is read again by every later request. If a task of
  yours is mid-flight, carry on with it instead.
- **`[quotabeat-cron] shield check`** / **`[quotabeat-cron] Weekly pause checkpoint…`**: follow the `UserPromptSubmit`
  context instruction — if it asks to schedule a `CronCreate` (renewal or checkpoint), run that call (load via
  `ToolSearch` if deferred) and reply with exactly `.` and nothing else; if it says a paused window has reset, go on
  with the paused work instead.
- **"… has reset …"**: go on with the paused work (and run any fresh Desktop shield `CronCreate` requested in context).
- **"No usage reading …"**: tell the user in one line; quotabeat can't stop the session at a mark until the readings
  come.

## Rules

- The user's messages come first.
- `/quotabeat stop` turns it off for this session.
