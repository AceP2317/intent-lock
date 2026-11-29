#!/usr/bin/env bash
# intent-guard.sh -- PreToolUse hook on ExitPlanMode, part of the intent-lock kit (MIT, Ian Provencher).
#
# Refuses to leave plan mode until the plan file is sealed:
#   1. an `## Intent` section closed by <!-- INTENT-LOCK:CONFIRMED -->, or <!-- INTENT-LOCK:WAIVED -->
#   2. exactly one of <!-- INTENT-LOCK:WATCH --> or <!-- INTENT-LOCK:WALK -->
# Either answer arms plan-handoff.sh for this exit, which opens a fresh auto-mode session on approval:
# a walk-away build under a /goal grader, or a watched build with no grader that stops at each watch
# stop the plan names. INTENT_LOCK_WATCH_HERE=1 arms nothing for a WATCH plan, so a watched build
# carries on in the planning window as Claude Code normally does.
# A WALK passes only when plan-handoff.sh --check-done can build a /goal from the plan's DONE line.
#
# Claude Code injects the plan's path (tool_input.planFilePath) and text (tool_input.plan) into this
# hook's input. Markers count only on a line of their own, outside fenced or indented code, so a plan
# that quotes the marker while explaining it is not sealed by accident.
#
# Fails open, loudly: when it cannot read the plan, lacks jq, or cannot arm a walk-away, the exit is
# allowed and the user and Claude are both told, so an unchecked exit never reads as a checked one.
# One printed object does both: systemMessage reaches the screen, and additionalContext reaches Claude
# while the exit still goes ahead. stderr alone is not enough, because Claude Code sends a hook's stderr
# to its debug log when the hook exits 0.
#
# Verdicts are logged to $INTENT_LOCK_STATE/guard.log (default ~/.claude/intent-lock-state/).
# Switch off for good:  touch ~/.claude/.intent-off
set -u

STATE="${INTENT_LOCK_STATE:-$HOME/.claude/intent-lock-state}"
input=$(cat 2>/dev/null) || input=''

warn() { printf 'intent-lock: %s\n' "$1" >&2; }
log()  { mkdir -p "$STATE" 2>/dev/null
         printf '%s  %s\n' "$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null)" "$1" >> "$STATE/guard.log" 2>/dev/null; }
# say: a warning for the user's screen and for Claude, printed once, as the exit goes ahead.
say() {
  warn "$1"
  jq -cn --arg m "intent-lock: $1" \
    '{systemMessage:$m, hookSpecificOutput:{hookEventName:"PreToolUse", additionalContext:($m + " Say this to the user in your next reply.")}}' 2>/dev/null
}

if ! command -v jq >/dev/null 2>&1; then
  warn "jq is not installed, so this plan exit was NOT checked"
  printf '%s\n' '{"systemMessage":"intent-lock: jq is not installed, so this plan exit was NOT checked","hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"intent-lock: jq is not installed, so this plan exit was NOT checked, and no fresh build session will open from it. Say this to the user in your next reply."}}'
  exit 0
fi
field() { printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null | tr -d '\r'; }

[ "$(field .tool_name)" = "ExitPlanMode" ] || exit 0

if [ -f "$HOME/.claude/.intent-off" ]; then
  warn "switched off by ~/.claude/.intent-off; this plan exit was NOT checked"
  log "OFF unchecked exit"
  exit 0
fi

sid=$(field .session_id); sid="${sid//[^A-Za-z0-9._-]/_}"
# This exit's own id, which the approval's input carries too, so the arm fires for this exit alone.
tu=$(field .tool_use_id); tu="${tu//[^A-Za-z0-9_-]/_}"
pf=$(field .tool_input.planFilePath)
plan=''
if [ -n "$pf" ] && { : < "$pf"; } 2>/dev/null; then
  plan=$(cat "$pf" 2>/dev/null)
else
  plan=$(printf '%s' "$input" | jq -r '.tool_input.plan // empty' 2>/dev/null)
fi
name="${pf##*[/\\]}"; [ -n "$name" ] || name="the plan"

if [ -z "${plan//[[:space:]]/}" ]; then
  say "could not read the plan (no readable planFilePath and no plan text), so this exit was NOT checked"
  log "UNCHECKED no plan text  $name"
  exit 0
fi

deny() {
  log "DENY $1  $name"
  warn "DENY $1  $name"
  jq -cn --arg r "intent-lock: $2 To switch the gate off: touch ~/.claude/.intent-off" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}

# Marker on a line of its own, outside ``` / ~~~ fences and indented code blocks, read by lib/marker.sh,
# the reader plan-handoff.sh reads the approved plan with.
if ! . "$(dirname "${BASH_SOURCE[0]}")/lib/marker.sh" 2>/dev/null; then
  say "lib/marker.sh is missing beside this hook, so this plan exit was NOT checked"
  log "UNCHECKED no marker reader  $name"
  exit 0
fi
has() { has_marker "$plan" "$1"; }

# Words under an "## Intent" heading, up to the seal. A seal over an empty section is not a seal.
intent_words() {
  printf '%s\n' "$plan" | awk '
    /^[ \t]*```/ { f = !f; next }
    f { next }
    /^[ \t]*<!-- INTENT-LOCK:(CONFIRMED|WAIVED) -->[ \t]*$/ { stop = 1 }
    /^#+[ \t]*[Ii]ntent/ && !stop { inh = 1; next }
    /^#+[ \t]/ && inh && !stop { inh = 0 }
    inh && !stop && !/^[ \t]*$/ && !/^[ \t]*<!--/ { n += NF }
    END { print n + 0 }'
}

if has CONFIRMED; then
  words=$(intent_words)
  [ "${words:-0}" -ge 40 ] || deny "hollow" "$name carries the CONFIRMED seal, but its Intent section holds only ${words:-0} words, so the seal landed and the answers did not. Write WHO / WHAT / NOT / WHY / HOW / DONE under an '## Intent' heading above the seal, then exit plan mode again."
  seal=confirmed
elif has WAIVED; then
  seal=waived
else
  deny "unsealed" "$name has no confirmed intent, so this plan may be built on assumed intent. Interrogate until the ledger is empty and the user confirms a restatement (put it inside the question box), then write WHO / WHAT / NOT / WHY / HOW / DONE as an '## Intent' section at the top of the plan file, sealed with the line <!-- INTENT-LOCK:CONFIRMED -->. To skip the Intent section for this one plan, the user can have you write <!-- INTENT-LOCK:WAIVED --> instead; the watch-or-walk question still comes after it."
fi

how=''
has WATCH && how=watch
if has WALK; then
  [ -z "$how" ] || deny "two-answers" "$name carries both <!-- INTENT-LOCK:WATCH --> and <!-- INTENT-LOCK:WALK -->. Keep the line matching the user's answer, delete the other, then exit plan mode again."
  how=walk
fi
here=0; [ "${INTENT_LOCK_WATCH_HERE:-}" = 1 ] && here=1
if [ "$here" = 1 ]; then
  watching="Watching: approval carries on in this window, because INTENT_LOCK_WATCH_HERE is set."
else
  watching="Watching: approval opens a fresh auto-mode session that builds the plan with no grader, and stops at each watch stop the plan names and before anything the plan does not cover, so list the watch stops in the plan."
fi
[ -n "$how" ] || deny "no-watch-walk" "$name is sealed, and one question is left. Ask the user in the question box: \"Will you watch this build, or walk away from it?\" $watching Walking away: approval opens a fresh auto-mode session that builds the plan under a /goal check made from the DONE slot. Write the answer into the plan as a line of its own, <!-- INTENT-LOCK:WATCH --> or <!-- INTENT-LOCK:WALK -->, then exit plan mode again."

# A walk-away exists to have a separate grader watch the build, so it passes only when the handoff
# says it can build the /goal from this plan. The handoff answers for itself rather than this file
# keeping a copy of its DONE pattern. The words are required as well as the exit code, so a missing
# or stand-in handoff that exits 0 having checked nothing does not count.
ho="$(dirname "${BASH_SOURCE[0]}")/plan-handoff.sh"
if [ "$how" = walk ]; then
  [ -f "$ho" ] || deny "walk-unchecked" "$name is answered walk away, but plan-handoff.sh is missing beside this hook ($ho), so no fresh session can open and nothing would grade the build. Put plan-handoff.sh back beside this hook, or ask the user whether to watch this build instead and change the plan's line to <!-- INTENT-LOCK:WATCH --> if they agree; with no handoff, a watched build carries on in this window."
  said=$(printf '%s' "$plan" | bash "$ho" --check-done "${pf:-(the plan)}" 2>&1); rc=$?
  said=${said//$'\r'/}
  # The advice follows the handoff's reason: a plan refused for its length has a DONE line already.
  case "$said" in
    *'4,000'*) fix="Shorten the DONE slot until the condition fits under 4,000 characters" ;;
    *) fix="Write the DONE slot as its own labeled line, such as '- **DONE:** <the check that settles it>'" ;;
  esac
  [ "$rc" -eq 0 ] && [[ $said == *'goal set from DONE'* ]] \
    || deny "walk-no-goal" "$name is answered walk away, but the handoff answered \"${said:0:240}\", so the fresh session would open with no grader. $fix, then exit plan mode again."
fi

rec="$STATE/handoff/$sid"
[ "$how" = walk ] && kind=walk-away || kind=watched
arm=1; note=''
if [ "$how" = watch ] && [ "$here" = 1 ]; then
  arm=0
elif [ "$how" = watch ] && [ ! -f "$ho" ]; then
  arm=0; note="plan-handoff.sh is missing beside this hook ($ho), so no fresh session can open; the watched build will carry on in this window"
fi
if [ "$arm" = 1 ]; then
  if [ -z "$sid" ]; then
    arm=0; note="no session id in the hook input, so the $kind handoff could not be armed; approval will carry on in this window"
  elif ! { mkdir -p "$STATE/handoff" && printf '%s %s\n' "${tu:--}" "${pf:--}" > "$rec"; } 2>/dev/null; then
    arm=0; note="could not write $rec, so the $kind handoff is NOT armed; approval will carry on in this window"
  fi
else
  [ -n "$sid" ] && rm -f "$rec" 2>/dev/null
fi
[ "$arm" = 1 ] && armed=" armed" || armed=''

log "ALLOW $seal $how$armed  $name"
warn "ALLOW $seal $how$armed  $name"
[ -n "$note" ] && say "$note"
exit 0
