#!/usr/bin/env bash
# What the fleet did, from the event log and the agents' Claude Code transcripts.
#
#   metrics.sh [--since 7d] [--json]
#   metrics.sh --morning [--since 12h]
#
# --morning prints the morning report of overnight mode instead (tick writes it to reports/fleet-morning-<date>.md). It
# answers "what needs me?" (references/output.md): Needs you first (the PRs ready to merge, what was parked for the
# owner, deferred and Verify items, failures, merge-order conflicts; "Nothing needs you." when empty), then one line of
# counts (merged, teams booted, decisions taken), then Decisions taken (each choice, not its question), Unverified (only
# for teams still running) and Takeovers (a repeated event reads as one line with the time it was first seen), each only
# when it has lines, and last Next: the one thing to do first.
#
# --since takes Nd (days), Nh (hours) or Nm (minutes); default 7d. One row per PR seen in the window:
#   ready_minutes   from the team's last `boot`/`next` before the PR's first `pr_ready` to that event
#   rework_rounds   distinct head SHAs among the PR's `pr_ready` and `signoff` events, minus one (SHAs are
#                   lowercased, and a short SHA counts as the full one it is a prefix of)
#   stalls          `stalled` events for the team between its start and the PR's end
#   missed_messages `brief_failed` events for the team in the window
#   tokens          input + cache read + cache creation + output tokens of every assistant turn in
#                   the team's transcripts (only the session files on the team's rows, live and archived:
#                   each `transcript` and the earlier ones in `transcripts`) between the PR's start and
#                   its merge (or now); lines are parsed one at a time and unparsable ones skipped
# Reads $FLEET_STATE_DIR/events.jsonl and the registry. The reply is the weekly table, | Week | Issues shipped | PRs |
# Rework | Median cycle |, then "Report: <path>": reports/fleet-metrics-<date>.md (common.sh report_dir), which holds
# that table and one row per PR. --json prints the per-PR rows instead and writes nothing.
# UNVERIFIED: the transcript line shape (`.timestamp`, `.type == "assistant"`, `.message.usage`).
# Internal command: Show per-PR metrics from the event log · e.g. metrics.sh --since 7d
set -euo pipefail
. "$(dirname "$0")/common.sh"

since=""; json=false; morning=false
while [ $# -gt 0 ]; do
  case "$1" in
    --since) since="${2:?--since needs a value like 7d}"; shift 2 ;;
    --json) json=true; shift ;;
    --morning) morning=true; shift ;;
    *) die "unknown option: $1" ;;
  esac
done
[ -n "$since" ] || { if $morning; then since=12h; else since=7d; fi; }
n="${since%[dhm]}"; unit="${since#"$n"}"
case "$n" in "" | *[!0-9]*) die "--since must look like 7d, 12h or 30m: $since" ;; esac
case "$unit" in d) secs=$((n * 86400)) ;; h) secs=$((n * 3600)) ;; m) secs=$((n * 60)) ;; *) die "--since must look like 7d, 12h or 30m: $since" ;; esac

now_iso="${FLEET_NOW:-$(now)}"
now_epoch="$(jq -rn --arg t "$now_iso" '$t | fromdateiso8601')"
cutoff="$(jq -rn --argjson e "$((now_epoch - secs))" '$e | todate')"
f="$(events_file)"
events='[]'; [ ! -s "$f" ] || events="$(jq -sc --arg c "$cutoff" '[.[] | select(.at >= $c)]' "$f")"

# The morning report: each section a heading, then its lines (or "none"), a blank line between blocks.
section() { printf '\n## %s\n\n%s\n' "$1" "${2:-none}"; }
if $morning; then
  rows="$("$FLEET_SCRIPTS/registry.sh" list --with-archived 2>/dev/null || echo '[]')"
  q="$("$FLEET_SCRIPTS/queue.sh" 2>/dev/null)" || q='{"ready":[],"not_ready":[],"on_hold":[],"notes":[]}'
  printf '# Morning report %s\n' "$(local_time "$now_epoch" %Y-%m-%d)"
  opt_section() { [ -z "${2:-}" ] || section "$1" "$2"; } # a section that only appears when it has lines (the report stays short)
  verify="$("$FLEET_SCRIPTS/linear.sh" verify-list 2>/dev/null)" || verify='[]'
  printf '%s' "$verify" | jq -e 'type == "array"' >/dev/null 2>&1 || verify='[]'
  # A deferred item still `not filed` is reconciled first: a deferred-filed note of the lead (`registry.sh note <lead>
  # deferred-filed <ISSUE> [item text]`, with no text it covers the lead's unfiled items) or, with a Linear key, an issue
  # whose title or description holds the item's text, turns it into one "- follow-up filed: ISSUE (item)" line.
  deferred=""
  while IFS=$'\t' read -r dkind dn dtext dmsg; do
    [ -n "$dkind" ] || continue
    if [ "$dkind" = open ]; then
      di="$(jq -r --arg n "$dn" --arg k "${dtext:0:80}" '[.[] | select(.name == $n) | (.notes // [])[] | select(.kind == "deferred-filed")
        | (.message | split(" ")) as $w | select(($w | length) == 1 or (.message | contains($k)))
        | $w[0]] | last // ""' <<<"$rows")"
      if [ -z "$di" ] && "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1; then di="$("$FLEET_SCRIPTS/linear.sh" find-text "${dtext:0:80}" 2>/dev/null)" || di=""; fi
      if [ -n "$di" ]; then dshort="${dtext:0:100}"; [ "${#dtext}" -le 100 ] || dshort="${dshort% *} …"; deferred+="- follow-up filed: $di ($dshort)"$'\n'; else deferred+="- deferred ($dn): $dmsg"$'\n'; fi
    else deferred+="- deferred ($dn): $dmsg"$'\n'; fi
  done < <(jq -r --arg c "$cutoff" '.[] | .name as $n | [(.notes // [])[] | select(.kind == "deferred")] | group_by(.message | split(" → ")[0])[] | last
      | select(.at >= $c or (.message | contains("not filed")))
      | [(if (.message | contains("→ not filed")) then "open" else "shown" end), $n, (.message | split(" → ")[0]), .message] | @tsv' <<<"$rows")
  # Takeovers: one line per (issue, holder) for a takeover or a release, per (issue, team) for a lost claim, with the time it
  # was first seen; the same event repeated (an older event log can hold a hundred of them) reads as one line.
  tk=""
  while IFS=$'\t' read -r tk_epoch tk_text; do
    [ -n "$tk_epoch" ] || continue
    tk+="- $tk_text (first seen $(local_time "$tk_epoch" %H:%M))"$'\n'
  done < <(jq -r 'def ep: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    [.[] | select(.type == "claim_takeover" or .type == "claim_released" or .type == "claim_lost")
      | ((.detail // "") | sub("^holder "; "") | split(": ")[0]) as $h
      | {at: (.at | ep), k: (.type + "|" + (.issue // "?") + "|" + (if .type == "claim_lost" then (.team // "?") else $h end)),
         t: (if .type == "claim_takeover" then "\(.issue // "?"): taken over by \($h)\(if ((.detail // "") | contains("PR merged")) then " (PR already merged)" else "" end)"
             elif .type == "claim_lost" then "\(.issue // "?"): this machine'"'"'s claim was released by another machine (\(.team // "?"))"
             else "\(.issue // "?"): released from \($h) (heartbeat lapsed, no open PR)" end)}]
    | unique_by(.k) | sort_by(.at) | .[] | [(.at | tostring), .t] | @tsv' <<<"$events")
  # Needs you: only what waits on the owner. The merge queue shows only its ready PRs (a PR not ready waits on its team).
  ready=""; [ "$(jq '.ready | length' <<<"$q")" = 0 ] || ready="$(render_queue "$(jq -c '.not_ready = [] | .on_hold = [] | .notes = []' <<<"$q")")"
  lines="$( {
    printf '%s' "$deferred" | awk '!seen[$0]++'
    jq -r --arg c "$cutoff" "$ESC_DEFS"'.[] | . as $row | .name as $n | (.notes // [])[] | select(.kind == "parked" and .at >= $c)
      | (.message | capture("^\\[esc (?<id>[^\\]]+)\\] (?<m>.*)$")? // {id: "", m: .}) as $p
      | select($p.id == "" or ([$row | escs[] | select(.id == $p.id and .resolved_at != null and ((.resolution // "") | startswith("parked for the human:") | not))] | length) == 0)
      | "- parked for you (\($n)): \($p.m)"' <<<"$rows"
    "$FLEET_SCRIPTS/registry.sh" escalations --open --parked 2>/dev/null | jq -r "$RENDER_DEFS"'.[] | "- parked for you (\(.name | md) \(.id)): \(.message | md) Recommended: \((.options // [])[0] // "none" | md). Answer: fleet decide \(.name | md) \(.id) --answer \"...\""' || true
    jq -r '.[] | "- Verify \(.issue) (\(.age_days) days old): check \(.check)\(if .expiry == "ask" then ". Still worth checking? With no answer by the next report it moves to Done" elif .expiry == "close" then ". No answer since the last report: moved to Done with a comment" else "" end)"' <<<"$verify"
    jq -r '.[] | select(.type == "failed" or .type == "dead") | "- failed: \(.name // .team): \(.type)\(if (.detail // "") != "" then " (" + .detail + ")" else "" end)"' <<<"$events" | sort -u
    { jq -r "$RENDER_DEFS"'.[] | select(.type == "pr_conflicting")
      | ((.detail // "") | sub("^after "; "") | split(", ") | map(select(test("^https?://\\S+/[0-9]+$")) | pr_cell(.)) | join(", ")) as $after
      | "- \(pr_cell(.pr)): conflicts \(if $after == "" then "with main" else "after " + $after end)"' <<<"$events"
    jq -r '.not_ready[] | select((.missing | index("conflicting")) != null) | "- \(.pr): conflicting now"' <<<"$q"; } | awk '!seen[$0]++'
  } )"
  needs="$ready"; [ -z "$lines" ] || needs="${needs:+$needs$'\n\n'}$lines"
  section "Needs you" "${needs:-Nothing needs you.}"
  # One line of counts instead of the lists: the merges are the owner's own, the boots and lessons are the loop's.
  merged="$(jq '[.[] | select(.type == "pr_merged") | .pr] | unique | length' <<<"$events")"
  booted="$(jq '[.[] | select(.type == "boot")] | length' <<<"$events")"
  decided="$(jq --arg c "$cutoff" '[.[] | (.notes // [])[] | select(.kind == "decision" and (.at // "") >= $c)] | length' <<<"$rows")"
  section "Since the last report" "Merged: $merged · Teams booted: $booted · Decisions taken: $decided"
  opt_section "Decisions taken" "$(jq -r --arg c "$cutoff" "$RENDER_DEFS"'.[] | .name as $n | (.notes // [])[]
    | select(.kind == "decision" and (.at // "") >= $c) | "- \($n | md): \(.message | split(" → ") | last | md)"' <<<"$rows")"
  opt_section "Unverified" "$(jq -r --arg c "$cutoff" "$RENDER_DEFS"'.[] | select((.updated_at // "") >= $c and (.status // "") != "Retired") | .name as $n
    | (.summary // "") | split("\n")[] | split("; ")[] | select(test("UNVERIFIED")) | "- \($n | md): \(sub("^UNVERIFIED:? *"; "") | md)"' <<<"$rows")"
  opt_section "Takeovers" "${tk%$'\n'}"
  # Next: the one thing to do first, the last line of the report.
  cands="$("$FLEET_SCRIPTS/linear.sh" candidates 2>/dev/null | jq -r 'if type == "array" then .[:5] | join(", ") else empty end' 2>/dev/null || true)"
  if [ -n "$ready" ]; then nxt="Merge $(jq -r '.ready[0].pr' <<<"$q") first."
  elif grep -q '^- parked for you' <<<"$lines"; then nxt="Answer the parked question above."
  elif grep -q '^- Verify' <<<"$lines"; then nxt="Check the Verify items above."
  elif grep -q '^- follow-up filed\|^- deferred' <<<"$lines"; then nxt="Queue or close the follow-ups above."
  elif [ -n "$lines" ]; then nxt="Look at the items above."
  elif [ -n "$cands" ]; then nxt="Nothing. The fleet picks next: $cands."
  else nxt="Queue work: nothing is left to pick (move issues to Todo)."; fi
  section "Next" "$nxt"
  exit 0
fi

prs="$(printf '%s' "$events" | jq -c --argjson now "$now_epoch" '
  def ep: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
  . as $ev
  | [$ev[] | select(.pr != null) | .pr] | unique
  | map(. as $pr
    | ([$ev[] | select(.pr == $pr)]) as $mine
    | ($mine | map(select(.team != null) | .team) | first // "") as $team
    | ([$mine[] | select(.type == "pr_ready")] | first) as $ready
    | ([$mine[] | select(.type == "pr_merged")] | first) as $merged
    | (if $ready == null then null else
        ([$ev[] | select(.team == $team and (.type == "boot" or .type == "next") and .at <= $ready.at)] | last // null) end) as $start
    | ($start.at // ($mine[0].at)) as $start_at
    | ($merged.at // ($now | todate)) as $end_at
    | {pr: $pr, team: $team, issue: ([$ev[] | select(.team == $team and .issue != null) | .issue] | last // null),
       started_at: $start_at, ready_at: ($ready.at // null), merged_at: ($merged.at // null), end_at: $end_at,
       ready_minutes: (if $ready == null then null else ((($ready.at | ep) - ($start_at | ep)) / 60 | floor) end),
       rework_rounds: ([$mine[] | select((.type == "pr_ready" or .type == "signoff") and .sha != null) | .sha | ascii_downcase] | unique
         | . as $all | [.[] | . as $s | select([$all[] | select(. != $s and startswith($s))] | length == 0)]
         | length | (if . > 0 then . - 1 else 0 end)),
       stalls: ([$ev[] | select(.type == "stalled" and .team == $team and .at >= $start_at and .at <= $end_at)] | length),
       missed_messages: ([$ev[] | select(.type == "brief_failed" and .team == $team)] | length)})')"

# tokens per PR from the team's transcripts
tokens_for() { # tokens_for <team> <from ISO> <to ISO>
  local list t files=()
  list="$("$FLEET_SCRIPTS/registry.sh" list --team "$1" --with-archived 2>/dev/null | jq -r '.[] | ((.transcript // empty), (.transcripts // [] | if type == "array" then .[] else empty end)) | select(type == "string")' | sort -u)" || list=""
  while IFS= read -r t; do
    [ -f "$t" ] && files+=("$t")
  done <<<"$list"
  [ "${#files[@]}" -gt 0 ] || { echo 0; return 0; }
  for t in "${files[@]}"; do cat "$t"; echo; done 2>/dev/null | jq -Rn --arg a "$2" --arg b "$3" '
    def ep: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    [inputs | (fromjson? // empty) | select(type == "object")
      | select(.type == "assistant" and (.timestamp | type == "string") and (.message.usage | type == "object"))
      | select((.timestamp | ep) >= ($a | ep) and (.timestamp | ep) <= ($b | ep))
      | .message.usage | (.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0) + (.output_tokens // 0)]
    | add // 0' 2>/dev/null || echo 0
}
out='[]'
while IFS= read -r p; do
  [ -n "$p" ] || continue
  tk="$(tokens_for "$(printf '%s' "$p" | jq -r .team)" "$(printf '%s' "$p" | jq -r .started_at)" "$(printf '%s' "$p" | jq -r .end_at)")"
  out="$(jq -c --argjson p "$p" --argjson t "${tk:-0}" '. + [$p + {tokens: $t}]' <<<"$out")"
done < <(printf '%s' "$prs" | jq -c '.[]')

if $json; then printf '%s\n' "$out"; exit 0; fi
if [ "$(printf '%s' "$out" | jq length)" = 0 ]; then render_line no_prs since="$since"; exit 0; fi
# The reply is the weekly table; the report file holds it and one row per PR.
weekly="$(render_metrics "$out")"
report="$(report_dir)/fleet-metrics-${now_iso:0:10}.md"
mkdir -p "$(dirname "$report")" || die "cannot create $(dirname "$report")"
{ printf '# Fleet metrics, the last %s to %s\n\n%s\n\n' "$since" "${now_iso:0:10}" "$weekly"
  render_metrics_prs "$out"; } >"$report" || die "cannot write $report"
reply "$weekly" "$(render_line report path="$report")"
