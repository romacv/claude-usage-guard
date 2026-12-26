#!/usr/bin/env bash
# usage-guard Stop and PostToolUse hook.
#
# Runs after each lead response (Stop) and after each lead tool call
# (PostToolUse, breach only, once per breach episode, so a long turn stands
# down before the hard limit cuts it). Reads the usage verdict and:
#   - no breach (real reading): clears any stale standdown marker;
#   - breach, standdown NOT yet in progress (no resume.json): writes the marker,
#     warns, and injects a directive telling the lead to run the usage-guard
#     skill STANDDOWN protocol (notify + checkpoint + schedule the resume cron).
#     additionalContext on a Stop hook continues the conversation once, so the
#     lead gets exactly one turn to execute it, then stops and stays idle until
#     the resume cron fires — no /loop, no OS scheduler needed;
#   - breach, standdown already in progress (resume.json exists): warns only, so
#     the injected directive fires once per standdown, never in a busy loop;
#   - nothing left to resume: the lead writes an idle checkpoint (empty lead_task
#     and resume_cron_id) and schedules nothing. New work in that session drops the
#     idle checkpoint at its first tool call, so it stands down like any other.
#
# On a breach the session transcript's most recent non-sidechain assistant
# entry names the model that served the session: /^claude-/i is native,
# anything else custom, unreadable unknown. A custom model never spends the
# plan quota the guard watches, so a custom session stands aside entirely —
# no marker, no pause, no directive; native and unknown guard as before, the
# kind + id land in the marker and a native breach message is tagged (claude).
#
# The marker is cleared only on a DEFINITE no-breach; an unknown reading
# (no_cache/stale_cache/bad_cache/no_data) leaves any active pause untouched.
# It never blocks on a breach; on an unknown reading whose refresh failed
# (http_*/backoff) it blocks once per 15 min per session, except a custom-model
# session, asking the lead to read get_usage.
set -uo pipefail

export RUBYOPT="-EUTF-8:UTF-8" # hooks may run with no locale: non-ASCII input would lose the session id
DIR="$HOME/.claude/usage-guard"
INPUT="$(cat 2>/dev/null)"
VERDICT="$("$DIR/guard.sh" 2>/dev/null)"
[ -z "$VERDICT" ] && exit 0

EVENT=Stop
if printf '%s' "$INPUT" | grep -Eq '"hook_event_name"[[:space:]]*:[[:space:]]*"PostToolUse"'; then
  EVENT=PostToolUse
  case "$VERDICT" in *'"breach":true'*) ;; *) exit 0 ;; esac
  AGENT_ID="$(printf '%s' "$INPUT" | ruby -rjson -e 'puts((JSON.parse(STDIN.read)["agent_id"] rescue "").to_s)' 2>/dev/null)"
  [ -n "$AGENT_ID" ] && exit 0
fi

SESSION_ID="$(printf '%s' "$INPUT" | ruby -rjson -e 'puts((JSON.parse(STDIN.read)["session_id"] rescue "").to_s)' 2>/dev/null)"
STOP_ACTIVE="$(printf '%s' "$INPUT" | ruby -rjson -e 'puts(((JSON.parse(STDIN.read)["stop_hook_active"] rescue false) == true) ? "1" : "0")' 2>/dev/null)"
TRANSCRIPT_PATH="$(printf '%s' "$INPUT" | ruby -rjson -e 'puts((JSON.parse(STDIN.read)["transcript_path"] rescue "").to_s)' 2>/dev/null)"

VERDICT="$VERDICT" EVENT="$EVENT" SESSION_ID="$SESSION_ID" STOP_ACTIVE="$STOP_ACTIVE" TRANSCRIPT_PATH="$TRANSCRIPT_PATH" ruby -rjson <<'RUBY'
# encoding: utf-8
v = (JSON.parse(ENV["VERDICT"]) rescue {})
dir = File.expand_path("~/.claude/usage-guard")
stop_active = ENV["STOP_ACTIVE"] == "1"
event = ENV["EVENT"] == "PostToolUse" ? "PostToolUse" : "Stop"
post = event == "PostToolUse"

# Session-scope the state so concurrent Claude Code sessions never share one
# marker/roster. session_id keys the files so each session gets its own state;
# the usage cache and config stay global (account-wide by nature).
sid = ENV["SESSION_ID"].to_s.gsub(/[^A-Za-z0-9_-]/, "")
suffix = sid.empty? ? "" : "-#{sid}"
marker = File.join(dir, "standdown#{suffix}.json")
resume = File.join(dir, "resume#{suffix}.json")

# Global reaper for orphaned markers. A stand-down marker/checkpoint belongs to
# a session that may never respond again (it stood down and went idle), so no
# per-session cleanup can reach it — some other live session's hook must sweep.
# A legitimately pending marker always has a FUTURE wake_at_epoch; one more than
# an hour past is provably dead. A marker with NO wake is a stand-down that
# scheduled no resume (nothing was left to resume), so it has no clock to expire
# against and its own session may never return — fall back to the file's own age
# and sweep it after a day. Skip files that will not parse, never guess.
now = Time.now.to_i
Dir.glob(File.join(dir, "{standdown,resume}-*.json")).each do |f|
  begin
    m = JSON.parse(File.read(f))
    w = m.is_a?(Hash) ? m["wake_at_epoch"].to_i : 0
    if w > 0
      File.delete(f) if w + 3600 < now
    else
      File.delete(f) if File.mtime(f).to_i + 86_400 < now
    end
  rescue Errno::ENOENT
    # a concurrent hook already removed it — fine
  rescue StandardError
    # unparseable/garbage epoch — leave it rather than guess
  end
end
Dir.glob(File.join(dir, "{blind,nudge}-*.stamp")).each do |f|
  File.delete(f) if File.mtime(f).to_i + 86_400 < now
rescue StandardError
  nil
end

# An idle checkpoint: the session stood down with nothing to resume, no job exists.
idle = lambda do
  r = (JSON.parse(File.read(resume)) rescue nil)
  r.is_a?(Hash) && r.key?("lead_task") && r["lead_task"].to_s.strip.empty? && r["resume_cron_id"].to_s.strip.empty?
end

# Which model served this session's latest response — the hook input carries
# no model field, so read the session transcript's most recent non-sidechain
# assistant entry (the hook fires right after one, so the tail holds it; a
# tail that yields nothing falls back to the whole file). Detection only: the
# kind + id tag the breach message and land in the marker; a breach itself
# never depends on the model, and an unreadable model tags nothing.
scan_entries = lambda do |lines|
  lines.reverse_each do |line|
    d = (JSON.parse(line) rescue nil)
    next unless d.is_a?(Hash)
    next if d["isSidechain"]
    m = d["message"]
    next unless m.is_a?(Hash)
    mid = m["model"]
    return mid if mid.is_a?(String) && !mid.strip.empty?
  end
  nil
end
detect_model = lambda do
  begin
    tp = ENV["TRANSCRIPT_PATH"].to_s
    raise StandardError, "no transcript" if tp.empty? || !File.exist?(tp)

    size = File.size(tp)
    if size > 65_536
      tail = File.open(tp, "rb") { |f| f.seek(size - 65_536); f.read.to_s.lines }
      scan_entries.(tail) || scan_entries.(File.readlines(tp))
    else
      scan_entries.(File.readlines(tp))
    end
  rescue StandardError
    nil
  end
end
unless v["breach"]
  File.delete(marker) if v["reason"].nil? && File.exist?(marker)
  File.delete(resume) if v["reason"].nil? && idle.()
  blind = File.join(dir, "blind#{suffix}.stamp")
  if v["reason"] && v["refresh"].to_s.match?(/\Ahttp_|\Abackoff\z/) && ENV["STOP_ACTIVE"] != "1" &&
     (!File.exist?(blind) || File.mtime(blind).to_i + 900 < now)
    blind_model = detect_model.()
    unless blind_model && !blind_model.match?(/\Aclaude-/i)
      File.write(blind, v["refresh"].to_s)
      puts JSON.generate({
        "decision" => "block",
        "reason" => "usage-guard is blind (#{v["reason"]}, refresh #{v["refresh"]}). Call mcp__ccd_session_mgmt__get_usage once; " \
                    "if the 5h window has <= #{v.dig("stop_at_remaining", "5h")}% left or the weekly one <= #{v.dig("stop_at_remaining", "7d")}%, " \
                    "run the usage-guard STANDDOWN protocol with its numbers; otherwise stop with no reply."
      })
    end
  end
  exit 0
end

v["by"] = "#{v["window"]} limit"

model_id = detect_model.()
if model_id
  v["model_id"] = model_id.strip.gsub(/[[:cntrl:]]/, "")[0, 64]
  v["model_kind"] = model_id.match?(/\Aclaude-/i) ? "native" : "custom"
else
  v["model_id"] = ""
  v["model_kind"] = "unknown"
end
# A session served by a non-Claude model doesn't spend the plan quota the
# guard watches — its requests go to the custom provider, so the plan window
# it reads is other sessions' burn, not its own. Stand aside silently and
# clear any pause an older hook wrote for it; unknown models keep the
# fail-safe behavior. Detection only named the model above; this is the one
# place the kind changes behavior.
if v["model_kind"] == "custom"
  File.delete(marker) if File.exist?(marker)
  exit 0
end

if post
  nudge = File.join(dir, "nudge#{suffix}.stamp")
  # A tool call over a minute after an idle checkpoint is new work: arm again.
  if idle.() && File.mtime(resume).to_i + 60 < now
    File.delete(resume)
    File.delete(nudge) if File.exist?(nudge)
  end
  exit 0 if File.exist?(resume)
  episode = v["wake_at_epoch"].to_i.to_s
  exit 0 if File.exist?(nudge) && File.read(nudge).strip == episode
  File.write(nudge, episode)
end

# Breach messages only ever fire for native/unknown sessions now — custom
# stands aside above — so the tag names the only kind that can pause.
tag = v["model_kind"] == "native" ? " (claude)" : ""

# Deferral penalty: each time this breach warning RE-fires because the user kept
# prompting instead of standing down, push the resume +5 min. Continuing past the
# limit burns more quota and genuinely delays the reset, so the SCHEDULED resume
# must move with it, not just the badge. First warning (no marker yet) shows the
# true wake; each genuine deferral adds 300s on top of guard.sh's current wake.
# A genuine deferral excludes a hook-forced re-entry (stop_hook_active:true — e.g.
# a /goal busy-loop) and is rate-limited to once per 300s of real wall-clock time,
# so a machine-driven loop can never push the resume faster than real time elapses
# (worst case 1:1). The lead reads the pushed time from this marker + the injected
# directive, so the cron moves too. Once a stand-down is active (resume latch
# present) the accumulated push is FROZEN — the marker is the lead's committed
# checkpoint reference, so we neither increment nor rewrite it (a stray
# post-standdown fire must not reset it back to base).
prev = File.exist?(marker) ? (JSON.parse(File.read(marker)) rescue {}) : {}
if File.exist?(resume)
  # Stand-down active: freeze the pushed wake, don't rewrite (the marker is
  # the committed checkpoint reference; a stray fire must not reset it).
  v["deferrals"] = prev["deferrals"].to_i
  %w[base_wake_at_epoch wake_at_epoch wake_at_iso].each { |k| v[k] = prev[k] if prev[k] }
else
  # Pre-stand-down: deferral push (+5 min per genuine ignored breach warning).
  can_defer = !post && File.exist?(marker) && !stop_active &&
              (now - prev["last_deferral_epoch"].to_i >= 300)
  deferrals = prev["deferrals"].to_i + (can_defer ? 1 : 0)
  base = v["wake_at_epoch"].to_i
  if base.positive?
    pushed = base + deferrals * 300
    v["base_wake_at_epoch"] = base
    v["wake_at_epoch"] = pushed
    v["wake_at_iso"] = Time.at(pushed).localtime.strftime("%Y-%m-%dT%H:%M:%S%:z")
  end
  v["deferrals"] = deferrals
  v["last_deferral_epoch"] = can_defer ? now : prev["last_deferral_epoch"].to_i
  File.write(marker, JSON.generate(v))
end

pct = ->(x) { x.nil? ? "?" : x.round }
clock = lambda do |epoch|
  return v["wake_at_iso"].to_s if epoch.nil?
  t = Time.at(epoch.to_i)
  t.strftime("%Y%m%d") == Time.now.strftime("%Y%m%d") ? t.strftime("%H:%M") : t.strftime("%b %-d %H:%M")
end
resume_at = clock.(v["wake_at_epoch"])

# Report the window that actually breached, not a hardcoded "5h". guard.sh emits
# window as "5h", "7d", or "5h+7d"; show that label and the remaining headroom of
# the tightest breached window, so a weekly-cap stand-down never reads as a 5h one.
win = v["window"].to_s
label = win.empty? ? "usage" : win
breached_rems = []
breached_rems << v["remaining_5h"] if win.include?("5h")
breached_rems << v["remaining_7d"] if win.include?("7d")
brem = breached_rems.compact.min

out = {
  "systemMessage" => "usage-guard: #{label} headroom #{pct.(brem)}% <= #{pct.(v["stop_at_remaining"])}% limit -- paused, #{idle.() ? "nothing to resume" : "resume #{resume_at}"}#{tag}."
}

# Inject exactly one directive per breach episode, latched so it never busy-loops.
# resume.json is the latch (written by STANDDOWN, removed by RESUME); stop_active
# brakes self-amplification on a hook-continued turn.
unless File.exist?(resume) || stop_active
  File.write(File.join(dir, "nudge#{suffix}.stamp"), v["base_wake_at_epoch"].to_i.to_s) unless post
  out["hookSpecificOutput"] = {
    "hookEventName" => event,
    "additionalContext" =>
      "usage-guard BREACH: #{label} headroom #{pct.(brem)}% <= #{pct.(v["stop_at_remaining"])}% limit#{tag}. " \
      "Invoke the usage-guard skill and run its STANDDOWN protocol NOW, before any other work. " \
      "If his last request is finished and no agent or task of yours is running: no notification and no scheduled job, only " \
      "write #{resume} with wake_at_epoch #{v["wake_at_epoch"].to_i} and empty lead_task and resume_cron_id, then end the turn, " \
      "with no text if he already has the answer. Otherwise PushNotification, then schedule the resume. " \
      "If #{resume} already exists, delete the job its resume_cron_id names (resume_kind scheduled_task -> " \
      "delete_scheduled_task, cron -> CronDelete). Schedule a one-shot resume for ~1 min after the reset at #{resume_at}: " \
      "in the desktop app (mcp__scheduled-tasks available) create_scheduled_task with taskId " \
      "usage-guard-resume-<first 8 chars of session_id>, fireAt = wake_at_iso + 1 min with UTC offset, whose self-contained " \
      "prompt, if #{resume} is absent, stops, else sends 'Invoke the usage-guard skill and run its RESUME protocol.' to your own " \
      "local_ id (mcp__ccd_session_mgmt__get_session self) via mcp__ccd_session_mgmt__send_message; if that tool is missing, " \
      "refused or errors, and in the terminal, CronCreate a one-shot (recurring: false) whose prompt runs the RESUME protocol. " \
      "Checkpoint to #{resume} (session-scoped, exactly this path) with goal, wake_at_epoch, resume_cron_id, resume_kind " \
      "(scheduled_task|cron), resume_retries 0 and lead_task: your unfinished work in full. " \
      "RESUME reads #{resume} and deletes #{resume} + #{marker} on completion. " \
      "Let running subagents finish; do not touch them. Then STOP and stay idle until the resume fires. " \
      "Reply one line: paused, resume #{resume_at}."
  }
end

puts JSON.generate(out)
RUBY
exit 0
