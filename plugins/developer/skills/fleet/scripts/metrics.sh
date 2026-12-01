#!/usr/bin/env bash
# What the fleet did, from the event log and the agents' Claude Code transcripts.
#
#   metrics.sh [--since 7d] [--json]
#   metrics.sh --morning [--since 12h]
#
# --morning prints the morning report of overnight mode instead (tick writes it to reports/fleet-morning-<date>.md;
# references/output.md has the shape). It opens with one bold sentence (what merged, how much needs the owner, how many
# teams run and how much is queued), then Needs you (the PRs ready to merge, what was parked for the owner, deferred and
# Verify items, failures, merge-order conflicts, and an empty queue while the run wants more teams), Shipped (the last
# ten merges with their issue, time to ready and rounds), How it went (this window against the one before it), Decisions
# taken for you, In flight (the teams running now) and Unverified, each only when it has lines.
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
  # whose title or description holds the item's text, turns it into one "- follow-up filed: ISSUE (item)" line, in the
  # first report after the item was deferred only.
  deferred=""
  while IFS=$'\t' read -r dkind dn dat dtext dmsg; do
    [ -n "$dkind" ] || continue
    if [ "$dkind" = open ]; then
      di="$(jq -r --arg n "$dn" --arg k "${dtext:0:80}" '[.[] | select(.name == $n) | (.notes // [])[] | select(.kind == "deferred-filed")
        | (.message | split(" ")) as $w | select(($w | length) == 1 or (.message | contains($k)))
        | $w[0]] | last // ""' <<<"$rows")"
      if [ -z "$di" ] && "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1; then di="$("$FLEET_SCRIPTS/linear.sh" find-text "${dtext:0:80}" 2>/dev/null)" || di=""; fi
      # Once filed, an item is the owner's only in the report after it was deferred; an older one is in the tracker already.
      if [ -n "$di" ] && [[ "$dat" < "$cutoff" ]]; then continue
      elif [ -n "$di" ]; then dshort="${dtext:0:100}"; [ "${#dtext}" -le 100 ] || dshort="${dshort% *} …"; deferred+="- follow-up filed: $di ($dshort)"$'\n'; else deferred+="- deferred ($dn): $dmsg"$'\n'; fi
    else deferred+="- deferred ($dn): $dmsg"$'\n'; fi
  done < <(jq -r --arg c "$cutoff" '.[] | .name as $n | [(.notes // [])[] | select(.kind == "deferred")] | group_by(.message | split(" → ")[0])[] | last
      | select(.at >= $c or (.message | contains("not filed")))
      | [(if (.message | contains("→ not filed")) then "open" else "shown" end), $n, .at, (.message | split(" → ")[0]), .message] | @tsv' <<<"$rows")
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
  # Is there work for the teams the run keeps? The tracker says what is queued; without a key the report leaves it out.
  live="$(jq -c '[.[] | select((.tier // "") == "Lead" and (.status // "") != "Retired")]' <<<"$rows")"
  running="$(jq '[.[] | select((.status // "") != "Parked")] | length' <<<"$live")"
  target="$(jq -r '[.[] | select(.name == "orchestrator") | (.target_teams // 0 | tonumber? // 0)][0] // 0' <<<"$rows")"
  cand=""; queued=""
  if "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1; then cand="$("$FLEET_SCRIPTS/linear.sh" candidates --detail 2>/dev/null)" || cand=""; fi
  [ -z "$cand" ] || jq -e 'type == "object" and (.bootable | type == "array")' <<<"$cand" >/dev/null 2>&1 || cand=""
  if [ -n "$cand" ]; then
    queued="$(jq --argjson l "$live" '[.bootable[] | select(.id as $i | [$l[].issue] | index($i) | not)] | length' <<<"$cand")"
    if [ "$queued" = 0 ] && [ "$target" -gt 0 ] && [ "$running" -lt "$target" ]; then
      lines="${lines:+$lines$'\n'}$(jq -r --arg r "$running" --arg t "$target" '
        def n($r): [.skipped[] | select(.reason == $r)] | length;
        ([.skipped[] | select(.reason == "no-role") | .id] | sort_by(sub("^.*-"; "") | tonumber? // 0)) as $nr
        | "- No work is queued: \($r) of \($t) teams running and nothing in Todo. \(n("parked")) parked in Backlog, \(n("blocked")) blocked, \($nr | length) without a role label\(if ($nr | length) > 0 then " (" + ($nr[0:5] | join(", ")) + (if ($nr | length) > 5 then ", …" else "" end) + ")" else "" end). Move what you want to Todo."' <<<"$cand")"
    fi
  fi
  needs="$ready"; [ -z "$lines" ] || needs="${needs:+$needs$'\n\n'}$lines"
  need_n=$(($(jq '.ready | length' <<<"$q") + $(printf '%s' "$lines" | grep -c '^- ' || true)))

  # What merged, and how the work went, for this window and the one before it (the same length), from the whole event log:
  # a PR's boot can be older than the window. ready_minutes and rework are counted as in the per-PR metrics below.
  prev_cut="$(jq -rn --argjson e "$((now_epoch - 2 * secs))" '$e | todate')"
  ev_src="$f"; [ -s "$f" ] || ev_src=/dev/null
  stats="$(jq -sc --arg a "$cutoff" --arg p "$prev_cut" --arg n "$now_iso" '
    def ep: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    . as $ev
    | def win($a; $b): [$ev[] | select(.at >= $a and .at < $b)] as $w
        | ([$w[] | select(.type == "pr_merged" and .pr != null) | .pr] | unique
           | map(. as $pr | [$ev[] | select(.pr == $pr)] as $mine
             | ($mine | map(.team // empty) | first // "") as $team
             | ([$mine[] | select(.type == "pr_ready")] | first) as $ready
             | (if $ready == null then null else ([$ev[] | select(.team == $team and (.type == "boot" or .type == "next") and .at <= $ready.at)] | last) end) as $start
             | {pr: $pr, team: $team, merged_at: ([$w[] | select(.type == "pr_merged" and .pr == $pr)] | first | .at),
                ready_minutes: (if $ready == null or $start == null then null else ((($ready.at | ep) - ($start.at | ep)) / 60 | floor) end),
                rework: ([$mine[] | select((.type == "pr_ready" or .type == "signoff") and .sha != null) | .sha | ascii_downcase] | unique
                  | . as $all | [.[] | . as $s | select([$all[] | select(. != $s and startswith($s))] | length == 0)]
                  | length | (if . > 0 then . - 1 else 0 end))})) as $prs
        | {prs: ($prs | sort_by(.merged_at) | reverse), any: (($w | length) > 0), merged: ($prs | length),
           booted: ([$w[] | select(.type == "boot")] | length),
           median: ([$prs[].ready_minutes | values] | sort | if length == 0 then null else .[(length / 2 | floor)] end),
           reworked: ([$prs[] | select(.rework > 0)] | length),
           stalls: ([$w[] | select(.type == "stalled")] | length),
           died: ([$w[] | select(.type == "dead")] | length)};
      {cur: win($a; $n + "~"), prev: win($p; $a)}' "$ev_src")"
  merged="$(jq '.cur.merged' <<<"$stats")"
  # A decision is a question answered for the owner (`fleet decide` notes it as "question → option" and comments it on the issue);
  # a lead's own note of kind decision, with no question, is the team's record, not the owner's.
  decided="$(jq --arg c "$cutoff" '[.[] | (.notes // [])[] | select(.kind == "decision" and (.message | contains(" → ")) and (.at // "") >= $c)] | length' <<<"$rows")"
  decided_prev="$(jq --arg c "$cutoff" --arg p "$prev_cut" '[.[] | (.notes // [])[] | select(.kind == "decision" and (.message | contains(" → ")) and (.at // "") >= $p and (.at // "") < $c)] | length' <<<"$rows")"

  # The first line is the whole report in one sentence: what merged, what waits on the owner, what the fleet has to do.
  case "$merged" in 0) head="Nothing merged since the last report." ;; 1) head="1 pull request merged since the last report." ;; *) head="$merged pull requests merged since the last report." ;; esac
  case "$need_n" in 0) head+=" Nothing needs you." ;; 1) head+=" 1 thing needs you." ;; *) head+=" $need_n things need you." ;; esac
  if [ "$target" -gt 0 ]; then head+=" $running of $target teams running"; elif [ "$running" = 1 ]; then head+=" 1 team running"; else head+=" $running teams running"; fi
  [ -z "$queued" ] || head+=", $queued queued"
  printf '\n**%s.**\n' "$head"
  opt_section "Needs you" "$needs"

  DUR='def dur: if . == null then "-" elif . < 60 then "\(.) min" else "\(. / 60 | floor) h \(. % 60) min" end;
    def cut($n): if length > $n then .[0:$n] | sub(" [^ ]*$"; "") + " …" else . end;
    def lead($rows; $t): [$rows[] | select(.team == $t and (.issue // "") != "")] | (map(select((.tier // "") == "Lead")) + .) | first // null;
    def what($rows; $t): lead($rows; $t) as $l | if $l == null then ($t | md)
      else (if ($l.issue_url // "") != "" then "[\($l.issue)](\($l.issue_url))" else $l.issue end) + (if ($l.issue_title // "") != "" then " " + ($l.issue_title | cut(70) | md) else "" end) end;'
  if [ "$merged" != 0 ]; then
    section "Shipped" "$(jq -r --argjson s "$stats" "$RENDER_DEFS $DUR"'. as $rows | $s.cur.prs as $prs
      | "\($prs | length) merged: " + ([$prs[] | .pr | capture("/(?<r>[^/]+)/pull/[0-9]+$")? | .r] | group_by(.) | sort_by(-length) | map("\(.[0]) \(length)") | join(" · ")),
        "",
        ($prs[0:10][] | "- \(what($rows; .team)): \(.pr)"
          + (if .ready_minutes != null then " (ready in \(.ready_minutes | dur)\(if .rework > 0 then ", \(.rework + 1) rounds" else "" end))" else "" end)),
        (if ($prs | length) > 10 then "- and \(($prs | length) - 10) more" else empty end)' <<<"$rows")"
  fi
  if [ "$(jq '.cur.any' <<<"$stats")" = true ]; then
    section "How it went" "$(jq -r --argjson s "$stats" --argjson dc "$decided" --argjson dp "$decided_prev" "$RENDER_DEFS $DUR"'. as $rows | $s.prev.any as $two
      | def row($l; $c; $p): if $two then "| \($l) | \($c) | \($p) |" else "| \($l) | \($c) |" end;
        (if $two then "| | This report | The period before |\n| --- | --- | --- |" else "| | This report |\n| --- | --- |" end),
        row("Pull requests merged"; $s.cur.merged; $s.prev.merged),
        row("Boot to ready, median"; $s.cur.median | dur; $s.prev.median | dur),
        row("Needed a second round"; $s.cur.reworked; $s.prev.reworked),
        row("Teams booted"; $s.cur.booted; $s.prev.booted),
        row("Stalls"; $s.cur.stalls; $s.prev.stalls),
        row("Agents that died"; $s.cur.died; $s.prev.died),
        row("Decisions taken for you"; $dc; $dp),
        ([$s.cur.prs[] | select(.ready_minutes != null)] | if length < 2 then empty else max_by(.ready_minutes)
          | "", "Slowest to ready: \(what($rows; .team)), \(.ready_minutes | dur)\(if .rework > 0 then " over \(.rework + 1) rounds" else "" end)." end)' <<<"$rows")"
  fi
  dec="$(jq -r --arg c "$cutoff" "$RENDER_DEFS $DUR"'. as $rows | .[] | . as $r | (.notes // [])[]
    | select(.kind == "decision" and (.message | contains(" → ")) and (.at // "") >= $c)
    | "- \(if ($r.issue // "") != "" then (if ($r.issue_url // "") != "" then "[\($r.issue)](\($r.issue_url))" else $r.issue end) else ($r.name | md) end): \(.message | split(" → ") | last | cut(160) | md)"' <<<"$rows")"
  # The footer is only true when fleet decide could comment on the issue: a tracker key, and writes not off.
  if [ -n "$dec" ] && "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1 && [ "$(linear_writes)" != off ]; then
    dec+=$'\n\n'"The question and the answer are in a comment on each issue; reply there to overrule one."
  fi
  opt_section "Decisions taken for you" "$dec"
  opt_section "In flight" "$(jq -r "$RENDER_DEFS $DUR"'. as $rows | [.[] | select((.tier // "") == "Lead" and (.status // "") != "Retired")] | sort_by(.name)[]
    | .team as $t | ([$rows[] | select(.team == $t and (.pr // "") != "") | .pr] | first // "") as $pr
    | "- \(what($rows; $t)): \(.status)\(if $pr != "" then ", " + $pr else "" end)"' <<<"$rows")"
  opt_section "Unverified" "$(jq -r --arg c "$cutoff" "$RENDER_DEFS"'.[] | select((.updated_at // "") >= $c and (.status // "") != "Retired") | .name as $n
    | (.summary // "") | split("\n")[] | split("; ")[] | select(test("UNVERIFIED")) | "- \($n | md): \(sub("^UNVERIFIED:? *"; "") | md)"' <<<"$rows")"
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
