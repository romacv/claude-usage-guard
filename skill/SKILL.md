---
name: usage-guard
description: Stand the lead session down when plan usage runs low and always schedule its resume. The hook on a breach orders STANDDOWN, the scheduled message orders RESUME, his request to go on orders CANCEL. Claude Code only.
---

# usage-guard

`bash ~/.claude/usage-guard/guard.sh` prints the verdict: `breach`, `remaining_5h`, `remaining_7d`, `stop_at_remaining`, `window`, `wake_at_iso`. An unknown reading (`reason`, `refresh`) is no breach unless it carries `stale: true`; on `http_*` or `backoff` read `mcp__ccd_session_mgmt__get_usage` instead. Never call the usage API.

Running subagents finish on their own; a hook refuses new ones during a breach. A request of his that takes a few calls is answered first, then the stand-down.

## STANDDOWN

Stop the work at once: the hard limit ends a turn with no hook and no resume. `<sid>` is the full session id; the marker is `~/.claude/usage-guard/standdown-<sid>.json`.

1. Take `wake_at_iso`, `window` and the remaining percent from the marker, never from a fresh reading: it holds the pushed time.
2. **Nothing left** (his last request is finished, no agent or task of mine runs): no notification, no scheduled job. If `resume-<sid>.json` exists, delete the job it names; write it as in step 5 with empty `lead_task` and `resume_cron_id`, and end the turn. New work in the session arms the guard again by itself.
3. `PushNotification` (proactive): `usage-guard: <window> <rem>% <= <limit>%, standing down, resume <HH:MM>`.
4. **Schedule the resume.** If `resume-<sid>.json` exists, first delete the job it names. Fire one minute after `wake_at_iso`.
   - Desktop app, own id from `mcp__ccd_session_mgmt__get_session({session_id: "self"})`:
     `create_scheduled_task({ taskId: "usage-guard-resume-<first 8 of sid>", description: "usage-guard resume", fireAt: "2026-07-18T01:02:00+07:00", notifyOnCompletion: false, prompt: "If ~/.claude/usage-guard/resume-<sid>.json is absent, stop. Otherwise send this message to session <local id> with mcp__ccd_session_mgmt__send_message: 'Invoke the usage-guard skill and run its RESUME protocol.' Do nothing else." })`
     Refused: use the terminal form in the same turn.
   - Terminal: `CronCreate({ cron: "2 1 18 7 *", recurring: false, prompt: "Invoke the usage-guard skill and run its RESUME protocol for ~/.claude/usage-guard/resume-<sid>.json; if it is absent, stop." })`
5. One write of `~/.claude/usage-guard/resume-<sid>.json`, no task left in progress:
   `{ "goal": "", "wake_at_epoch": 0, "resume_cron_id": "<id>", "resume_kind": "scheduled_task|cron", "resume_retries": 0, "lead_task": "<unfinished work with full state>" }`
6. End the turn.

## RESUME

1. No `resume-<sid>.json`: cancelled, stop.
2. Run `guard.sh`. Still a breach: raise `resume_retries`, schedule again five minutes out, update the id, stop. At 3 retries notify him and stop.
3. Clean up: delete this session's `resume-` and `standdown-` files, the fired task (`delete_scheduled_task`) and its folder `~/.claude/scheduled-tasks/usage-guard-resume-<first 8 of sid>`. Never another session's.
4. `lead_task` empty: end with no text. Else `PushNotification` `usage-guard: limits reset, resuming.` and continue from `lead_task`.

## CANCEL

`bash ~/.claude/usage-guard/cancel.sh <sid>` clears both files and prints the job id: delete that job by its kind (a terminal cron only from its own window). There is no mute: a session still in breach stands down again.
