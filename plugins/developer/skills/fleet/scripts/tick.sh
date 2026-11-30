#!/usr/bin/env bash
# One Orchestrator tick: everything that changed since the last tick, as one JSON array.
# A quiet tick prints nothing and exits 0; the Orchestrator's whole reply to it is one line.
# Run by loop-tick.sh from launchd (schedule.sh); the Orchestrator calls it itself only when no schedule is installed.
#
#   tick.sh [--team T]
#
# A Parked team (park.sh) is skipped throughout: no nudge, no respawn, no Stalled or Zombie, no PR discovery, and it
# still covers its repo for repo_without_team. Its claim is kept, so the heartbeat goes on. Its PR is still read: a
# merge is a pr_merged, and a conflict after another PR's merge unparks it (pr_conflicting).
# Each event that wakes the Orchestrator (WAKE_TYPES in common.sh) also gets its reply rendered once into
# $FLEET_STATE_DIR/notices.log (references/output.md); `fleet status` prints the ones not shown yet.
# Events (each has type, team, name; url where a PR exists). Each is reported once; what has
# been reported lives in $FLEET_STATE_DIR/tick.state.json.
#   stalled         still Stalled a tick after the nudge (a newly Stalled agent gets one nudge, no event)
#   lead_waiting    a lead has had a message queued (queued_at) for LEAD_QUEUE_MINS (3) while its tester has signed off: one nudge; if it is still working on a later tick, one Escape and the message again
#   failed          a row went Failed (a restart or a brief that did not arrive), once on the transition
#   dead            status.sh says Zombie, on the transition; the row is also respawned (respawn.sh) within
#                   a budget, and the second death inside the window escalates P1 instead
#   needs_input     an agent stopped by an API error (expired login); status_detail on its row says which
#   brief_failed    a brief never arrived (the row stays Failed): tick re-sent its pointer once and that did
#                   not arrive either. Once per (agent, brief file)
#   stale_version   a team has an agent on an older plugin version than the one installed (its row's
#                   plugin_version); switching it at the next `next.sh` waits for the user's go (a decision).
#                   Once per (team, installed version)
#   escalation      an open escalation not yet reported (keyed by agent name and escalation id)
#   pr_opened       a team with no PR on any row has an open PR whose head branch it pushed (one gh pr list --state
#                   open per repo, common.sh head_team; even when the builder skipped its done step): recorded on the
#                   builder's row, the lead is told to start the tester. Once per PR.
#   pr_ready        the row's PR is open, mergeable, checks green (or none exist and the repo is in
#                   no_pr_ci in config.toml), the tester's signed-off SHA is the PR head, no body line starts with
#                   "Do not merge" or "Hold:", the owner has not put it on hold (fleet hold: an unhold makes it ready again, and
#                   it fires again), the PR is not a draft, and every PR its body says it merges after
#                   ("Merge after #N", "Depends on <url>", "Stacked on #N") is no longer open. Once per (PR, head SHA).
#                   While a team's PR is ready and every agent of the team is Done or Idle, on that tick or a later one,
#                   the team reads Ready and holds no slot; nothing parks it.
#   pr_merged       every PR of the team was merged. Once per PR. The loop retires the team at once (retire.sh
#                   --outcome Shipped); the event says whether it could (`retired`).
#   pr_conflicting  a PR that was ready (the tick before, or since while mergeable read unknown), or has a sign-off, is
#                   CONFLICTING: it leaves the merge queue and its lead is told to bring it up to date by merging
#                   main into it (a merge commit) and have the tester sign off again, naming the PRs merged since the
#                   last tick that share files with it (merged), or main when none. A team that is Parked, or has a
#                   Done or Zombie agent, is brought back first (catchup.sh), twice at most per PR, then a P1
#                   escalation. Once per (PR, head); `catchup_refused` when a cap kept it from coming back.
#   input_pending   text sits unsent in the input box of an idle agent (read from its screen, `input_line`): the row gets
#                   `input_flag`, once per (agent, text) a wake; nothing is sent or cleared (tell clears the box first)
#   repo_without_team  a repo in config.toml `repos` with no live team, when it becomes so
#   disk, disk_ok   free disk crossed below warn_free_gb, and recovered
#   slot_free       fewer live teams than target_teams (orchestrator row) and max_teams: the Orchestrator picks and
#                   boots. Once per (live count, target)
#   claim_takeover  a team's issue now carries another machine's label (once per team, issue and holder, however many ticks
#                   its Done or Parked row stays); `merged` when every PR on its rows already merged (a note, not a P1)
#   claim_lost      a team's issue that this machine claimed carries no machine label any more: another machine
#                   released it as lapsed (once per team and issue; not while linear_writes is off)
#   claim_released  another machine's lapsed claim with no open PR was released (linear.sh release --lapsed)
#   claim_held_pr   another machine's lapsed claim has an open PR, so it was left alone
#   claim_lapsed    another machine's claim lapsed (writes off, test mode) or has no heartbeat; left alone, read-only.
#                   The three claim_ events: once per (issue, holder, heartbeat); not with --team
#   comment_pending a new comment on an issue has nobody to go to: its team could not be brought back for it (once per
#                   comment; sent again every tick), its team is retired while the PR is open (once; not with --team),
#                   or the PR has merged or closed (once)
# Not an event: once a day per repo in config.toml `repos` (not with --team), tick sweeps its stale remote branches with
#                   branches.sh (state `branches_swept`, repo to date). Nobody is woken; each deletion is logged as a
#                   branches_deleted event, listed in the morning report. Skipped, with one warning a day, while the
#                   permission rule Bash(git push origin --delete:*) is missing; a sweep that failed is retried next tick.
# Not an event: a new comment on a team's issue (from the owner or another machine; the fleet's own start "[fleet]")
#                   is told to that team's lead once, as quoted data (linear.sh comments), and the lead re-reads the issue.
#                   A Done or Parked team with an open PR is brought back for it, as a fix. The comment stays open on the
#                   lead's row until it is answered, and the PR is not ready while it is ("comment not answered").
#   usage_limit     agents stopped on the plan's usage limit: no boot until usage_until, once per episode (usage_guard)
#   status_changed  the status table or the set of PRs ready to merge changed, at most once per status_mins / merge_push_mins
#   main_red        under fleet run: CI on a repo's default branch failed (gh run list, every 10 minutes); one push, no team stops
#   signoff_failed  under fleet run: a team's tester finished with outcome Failed, without signing the PR head off; one push
#   claims_unavailable  teams hold issues but no Linear key is configured (once)
#   claims_readonly     teams hold issues and a key exists, but linear_writes = off (once)
# With a key and linear_writes allowing it, every tick makes ONE heartbeat mutation (linear.sh heartbeat), first of
# all, before herdr is checked and with or without claimed rows;
# with a key, one read per claimed issue (holder), Done rows included. Tick never runs linear.sh migrate.
# Once a week (ISO week, in the state file) tick also runs `registry.sh archive`.
# One tick at a time: tick.lock (mkdir; pid and start time inside). A tick that finds a held lock exits 0
# quietly (tick_skipped on stderr); a lock whose holder pid is no longer running is recovered.
# PR state is read with `gh pr view` / `gh pr list` (FLEET_GH), read-only. A gh failure for one PR is logged on
# stderr and skips that PR for this tick; no gh on PATH is one warning and no PR events.
set -euo pipefail
. "$(dirname "$0")/common.sh"
# Before anything that can end the tick (herdr down, a held lock, a registry read): the machine label's heartbeat is
# refreshed, so a claim made while the loop was off never reads as lapsed to another machine. Rows are not needed,
# and a failure only warns.
HB_DONE=0
# hb_run: one heartbeat; its stderr (the reason a summary or the write was dropped) is logged with the time, not discarded.
hb_run() {
  local err rc=0 l; err="$("$FLEET_SCRIPTS/linear.sh" heartbeat 2>&1 >/dev/null)" || rc=$?
  while IFS= read -r l; do l="${l#fleet: warning: }"; [ -z "$l" ] || printf 'fleet: %s heartbeat: %s\n' "${FLEET_NOW:-$(now)}" "$l" >&2; done <<<"$err"
  [ "$rc" = 0 ] || warn "linear.sh heartbeat failed"
}
if "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1 && [ "$(linear_writes)" != off ]; then
  HB_DONE=1
  hb_run
fi
require_herdr
registry="$FLEET_SCRIPTS/registry.sh"

team=""
while [ $# -gt 0 ]; do
  case "$1" in
    --team) team="${2:?--team needs a name}"; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac
done

# --- one tick at a time -------------------------------------------------------------------------------
# An mkdir lock (no flock on macOS) around the whole tick, from the state read to the state write, with the
# holder's pid and start time inside. Held: this tick exits 0, quietly (tick_skipped on stderr). The trap frees
# the lock on exit and on INT/TERM/HUP. SIGKILL or a power cut bypasses the trap, so a lock whose holder pid is
# no longer running is recovered (pid check only, never by age), under a short mutex so two ticks cannot both
# break it. A lock with no pid yet, or a live one, is left alone.
lockdir="$FLEET_STATE_DIR/tick.lock"
mkdir -p "$FLEET_STATE_DIR"
# pid_gone <pid>: true only when kill -0 says there is no such process. "Not permitted" (another user's
# process, or a sandbox that denies the probe) and any other answer count as alive, so a live lock is never broken.
pid_gone() { local e; e="$(kill -0 "$1" 2>&1)" && return 1; case "$e" in *"No such process"*) return 0 ;; *) return 1 ;; esac; }
if ! mkdir "$lockdir" 2>/dev/null; then
  lpid="$(cat "$lockdir/pid" 2>/dev/null || true)"
  if [[ "$lpid" =~ ^[0-9]+$ ]] && pid_gone "$lpid" && mkdir "$lockdir.recover" 2>/dev/null; then
    # Re-read under the mutex: another tick may have recovered it and taken a new lock meanwhile.
    if [ "$(cat "$lockdir/pid" 2>/dev/null || true)" = "$lpid" ]; then
      rm -rf "$lockdir"; printf 'fleet: tick_lock_recovered: the holder (pid %s) is gone\n' "$lpid" >&2
    fi
    rmdir "$lockdir.recover" 2>/dev/null || true
  fi
  if ! mkdir "$lockdir" 2>/dev/null; then
    printf 'fleet: tick_skipped: another tick holds %s (pid %s); remove it if no tick is running\n' "$lockdir" "$(cat "$lockdir/pid" 2>/dev/null || echo unknown)" >&2; exit 0
  fi
fi
printf '%s\n' "$$" >"$lockdir/pid"; date +%s >"$lockdir/started"
# Keys config.toml has and config.example.toml does not: warned about once per change of config.toml (its cksum in
# config.warned), not on every tick (loop.log). boot warns on every run.
cfg_ck="$({ cksum <"$FLEET_CONFIG_DIR/config.toml"; } 2>/dev/null | awk '{ print $1 }' || true)"
if [ "$cfg_ck" != "$(cat "$FLEET_STATE_DIR/config.warned" 2>/dev/null || true)" ]; then
  config_warn_unknown; printf '%s\n' "$cfg_ck" >"$FLEET_STATE_DIR/config.warned" 2>/dev/null || true
fi
FLEET_TICK_ID="$(now)-$$"; export FLEET_TICK_ID # one tick, one Linear viewer read (linear.sh caches by it)

# State and events live in files, never in argv (ARG_MAX). st_upd <jq args> '<program using $st>'
# replaces the state with the program's result.
# They sit in the state dir (private to this machine's fleet) and the trap is set before they exist.
STATE_FILE=""; EVENTS_FILE=""; QUEUE_FILE=""; STEP_ERR=""; LEAD_FILE=""; ghtmp=""
cleanup() {
  rm -rf "$lockdir"
  [ -z "$STATE_FILE" ] || rm -f "$STATE_FILE" "$STATE_FILE.new"
  [ -z "$EVENTS_FILE" ] || rm -f "$EVENTS_FILE" "$EVENTS_FILE.new"
  [ -z "$QUEUE_FILE" ] || rm -f "$QUEUE_FILE"
  [ -z "$STEP_ERR" ] || rm -f "$STEP_ERR"
  [ -z "$LEAD_FILE" ] || rm -f "$LEAD_FILE"
  [ -z "$ghtmp" ] || rm -f "$ghtmp"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM HUP
STATE_FILE="$(mktemp "$FLEET_STATE_DIR/.tick-state.XXXXXX")"; EVENTS_FILE="$(mktemp "$FLEET_STATE_DIR/.tick-events.XXXXXX")"
QUEUE_FILE="$(mktemp "$FLEET_STATE_DIR/.tick-queue.XXXXXX")"; STEP_ERR="$(mktemp "$FLEET_STATE_DIR/.tick-step.XXXXXX")"
LEAD_FILE="$(mktemp "$FLEET_STATE_DIR/.tick-lead.XXXXXX")"; ghtmp="$(mktemp "$FLEET_STATE_DIR/.tick-gh.XXXXXX")"
tick_state >"$STATE_FILE"; echo '[]' >"$EVENTS_FILE"
st_upd() {
  local n=$# prog; prog="${!n}"; set -- "${@:1:$((n - 1))}"
  jq -c "$@" ". as \$st | $prog" "$STATE_FILE" >"$STATE_FILE.new" && mv "$STATE_FILE.new" "$STATE_FILE"
}
add_events() { jq -c --slurpfile b <(printf '%s' "$1") '. + $b[0]' "$EVENTS_FILE" >"$EVENTS_FILE.new" && mv "$EVENTS_FILE.new" "$EVENTS_FILE"; }

# --- steps ----------------------------------------------------------------------------------------------
# Each part of the tick is a step: a function run in a subshell under set -e, so a command that fails ends that step and
# nothing else. Steps share only the state and events files, which keep what each step wrote even when a later one
# fails. A failed step's error is printed (loop.log) and counted in the state (step_fails, per step, reset when it
# passes). A tool that is installed but does not answer fails its step the same way, never the tick.
step_test_fail() { false; echo "ran past a failed command" >&2; }
# A step that passes costs no extra process: one error file serves every step, and the steps that failed on the last
# tick are read once (STEP_FAILED), so only those clear their count.
STEP_FAILED=""
step() { # step <name> <function>
  local name="$1" rc=0 line; shift
  [ -n "$STEP_FAILED" ] || STEP_FAILED=" $(jq -r '(.step_fails // {}) | keys | join(" ")' "$STATE_FILE" 2>/dev/null || true) "
  [ "${FLEET_TEST:-}" != 1 ] || [ "${FLEET_FAIL_STEP:-}" != "$name" ] || set -- step_test_fail # tests only: make this step fail
  # Not `( ... ) || rc=$?`: bash ignores set -e on the left of ||, and the step would run on past a failed command.
  set +e; ( set -euo pipefail; "$@" ) 2>"$STEP_ERR"; rc=$?; set -e
  [ ! -s "$STEP_ERR" ] || cat "$STEP_ERR" >&2
  if [ "$rc" = 0 ]; then
    case "$STEP_FAILED" in *" $name "*) st_upd --arg n "$name" '$st + {step_fails: (($st.step_fails // {}) | del(.[$n]))}' || true ;; esac
  else
    line="$({ grep -v '^[[:space:]]*$' "$STEP_ERR" || true; } | tail -n 1 | tr -d '\000-\037' | cut -c1-200)"
    printf 'fleet: warning: tick step %s failed (exit %s)%s\n' "$name" "$rc" "${line:+: $line}" >&2
    st_upd --arg n "$name" --arg l "${line:-exit $rc}" --arg at "${FLEET_NOW:-$(now)}" \
      '(($st.step_fails // {})[$n] // {}) as $o | $st + {step_fails: (($st.step_fails // {}) + {($n): ($o + {count: (($o.count // 0) + 1), line: $l, since: ($o.since // $at)})})}' || true
  fi
  return 0
}
# lead_event <team> <key> <text>: note something that just happened for the team's lead, once per key. Nothing is sent
# here: lead_events_send sends what a tick noted for a lead as one message. Never for a Parked team, or one whose lead is gone.
lead_event() {
  local t="$1" k="$2" txt="$3" ls
  [ -n "$t" ] && [ "$t" != null ] || return 0
  [ "$(jq --arg k "$k" '(.lead_told // []) | index($k) != null' "$STATE_FILE")" != true ] || return 0
  ls="$("$registry" get "$t/lead" 2>/dev/null | jq -r '.status // ""')" || ls=""
  case "$ls" in "" | Parked | Retired | Zombie) return 0 ;; esac
  jq -cn --arg t "$t" --arg k "$k" --arg x "$txt" '{t: $t, k: $k, x: $x}' >>"$LEAD_FILE"
}
# lead_events_send: one message per lead with everything the tick noted for it, in the order it happened (a done report, a
# sign-off, CI, ready). The send is --no-confirm (herdr took it), so a tick never waits on a delivery check; a send that
# fails is not recorded and goes again next tick.
lead_events_send() {
  local t txt keys
  [ -s "$LEAD_FILE" ] || return 0
  while IFS=$'\x1f' read -r t txt keys; do
    [ -n "$t" ] || continue
    if "$FLEET_SCRIPTS/tell.sh" "$t/lead" "$txt" --no-confirm >/dev/null 2>&1; then
      st_upd --argjson k "$keys" '$st + {lead_told: ((($st.lead_told // []) + $k) | unique)}'
      ev_log lead_told team="$t" detail="$(jq -r 'map(split("|")[0]) | unique | join(",")' <<<"$keys")"
    fi
  done < <(jq -rs 'unique_by(.k) | group_by(.t)[]
      | sort_by({"done": 0, "signoff": 1, "ci": 2, "ready": 3}[.k | split("|")[0]] // 4)
      | [.[0].t, (map(.x | gsub("[\u001f\n]"; " ")) | join(" / ")), (map(.k) | tojson)] | join("\u001f")' "$LEAD_FILE")
  : >"$LEAD_FILE"
}
# step_lead_events: a worker's done report and a tester's sign-off go to the lead on the tick they appear, in one message
# with what the PR step noted for it (CI, ready). The first tick
# with no record only notes what is there (nothing old is re-sent after an upgrade).
step_lead_events() {
  local rows first k t txt
  rows="$("$registry" list ${team:+--team "$team"})"
  first=false; [ "$(jq 'has("lead_told")' "$STATE_FILE")" = true ] || first=true
  while IFS=$'\x1f' read -r k t txt; do
    [ -n "$k" ] || continue
    if $first; then st_upd --arg k "$k" '$st + {lead_told: ((($st.lead_told // []) + [$k]) | unique)}'; continue; fi
    lead_event "$t" "$k" "$txt"
  done < <(jq -r '.[] | select(.tier == "Worker" and .status != "Retired") | . as $r
      | ((select(.status == "Done" and (.done_at // "") != "")
          | ["done|\(.name)|\(.done_at)", .team, "\(.name | split("/")[1:] | join("/")) reported done (\(.outcome // "no outcome")): \((.summary // "") | .[0:300])"]),
         (select((.signoff | objects | .sha) != null)
          | ["signoff|\(.name)|\(.signoff.sha)", .team, "\(.name | split("/")[1:] | join("/")) signed \(.signoff.pr // "the PR") off at \(.signoff.sha | .[0:7])."]))
      | map(tostring | gsub("[\u001f\n]"; " ")) | join("\u001f")' <<<"$rows")
  $first && [ "$(jq 'has("lead_told")' "$STATE_FILE")" != true ] && st_upd '$st + {lead_told: []}' || true
  lead_events_send
}

# tick_failing: a step that failed on this tick and the one before raises one event per run of failures, carrying the
# step and its last error line (no agent text). It is emitted again only after the step has passed once.
step_health() {
  add_events "$(jq -c '[(.step_fails // {}) | to_entries[] | select(.value.count >= 2 and ((.value.emitted // false) | not))
    | {type: "tick_failing", team: "", name: .key, detail: .value.line, since: .value.since}]' "$STATE_FILE")"
  st_upd '$st + {step_fails: (($st.step_fails // {}) | with_entries(if .value.count >= 2 then .value.emitted = true else . end))}'
}

# --- claims: heartbeat, takeover -------------------------------------------------------
# One heartbeat mutation per tick, however many issues are claimed (linear.sh heartbeat), and only when
# linear_writes allows it (off is the default: one claims_readonly event, the first time only). Without a
# key nothing is called: one claims_unavailable event, once. Tick never migrates; that is a release step.
# Done rows count: a team waiting on a merge keeps its claim.
claim_rows="$("$registry" list ${team:+--team "$team"} | jq -c '[.[] | select((.issue // "") != "" and .tier != "Orchestrator" and .status != "Retired")]')"
heartbeat() {
  local rows_n; rows_n="$(printf '%s' "$claim_rows" | jq length)"
  if "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1; then
    if [ "$(linear_writes)" = off ]; then
      if [ "$rows_n" != 0 ] && [ "$(jq -r '.claims_readonly_emitted // false' "$STATE_FILE")" != true ]; then
        add_events '[{"type": "claims_readonly", "team": "", "name": "", "detail": "linear_writes = off; no heartbeat is written, takeover checks still read"}]'
        st_upd '$st + {claims_readonly_emitted: true}'
      fi
    else
      [ "$rows_n" = 0 ] || [ "$HB_DONE" = 1 ] ||
        hb_run
    fi
  elif [ "$rows_n" != 0 ] && [ "$(jq -r '.claims_unavailable_emitted // false' "$STATE_FILE")" != true ]; then
    add_events '[{"type": "claims_unavailable", "team": "", "name": "", "detail": "no Linear key; heartbeat and takeover checks are off"}]'
    st_upd '$st + {claims_unavailable_emitted: true}'
  fi
}
# A team of ours whose issue now carries another machine's label was taken over: report it once. One whose issue
# carries no machine label at all, while its rows say this machine claimed it (claimed_by), lost its claim: another
# machine's sweep released it as lapsed (this one slept past lease_hours), and our heartbeat never puts the label back.
# Report that once too (claim_lost), so this machine learns before someone else picks the issue; only while Linear
# writes are not off, since a team moved unclaimed carries no claimed_by.
claims_taken_over() {
  "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1 || return 0
  local t i c h writes merged; writes="$(linear_writes)"
  while IFS=$'\t' read -r t i c; do
    [ -n "$i" ] || continue
    h="$("$FLEET_SCRIPTS/linear.sh" holder "$i" 2>/dev/null)" || { warn "could not read the holder of $i"; continue; }
    if printf '%s' "$h" | jq -e '.holder == null' >/dev/null 2>&1; then
      [ -n "$c" ] && [ "$writes" != off ] || continue
      if [ "$(jq --arg k "$t|$i" '(.lost_emitted // []) | index($k) == null' "$STATE_FILE")" = true ]; then
        add_events "$(jq -cn --arg t "$t" --arg i "$i" '[{type: "claim_lost", team: $t, name: ($t + "/lead"), issue: $i}]')"
        st_upd --arg k "$t|$i" '$st + {lost_emitted: ((($st.lost_emitted // []) + [$k]) | unique)}'
      fi
      continue
    fi
    printf '%s' "$h" | jq -e '.holder != null and (.ours | not)' >/dev/null 2>&1 || continue
    h="$(printf '%s' "$h" | jq -r .holder)"
    if [ "$(jq --arg k "$t|$i|$h" '(.takeover_emitted // []) | index($k) == null' "$STATE_FILE")" = true ]; then
      # merged: every PR on the team's rows already merged (pr_merged_emitted), so the takeover is a note, not a P1.
      merged="$(jq -n --arg t "$t" --argjson rows "$claim_rows" --slurpfile stf "$STATE_FILE" '[$rows[] | select(.team == $t) | (.pr // empty), (.prs // [])[] | select(. != "")] | unique
        | length > 0 and all(.[]; . as $u | (($stf[0].pr_merged_emitted // []) | index($u)) != null)')"
      add_events "$(jq -cn --arg t "$t" --arg i "$i" --arg h "$h" --argjson m "$merged" '[{type: "claim_takeover", team: $t, name: ($t + "/lead"), issue: $i, holder: $h} + (if $m then {merged: true} else {} end)]')"
      st_upd --arg k "$t|$i|$h" '$st + {takeover_emitted: ((($st.takeover_emitted // []) + [$k]) | unique)}'
    fi
  done < <(printf '%s' "$claim_rows" | jq -r 'group_by(.team + "|" + .issue) | .[] | [.[0].team, .[0].issue, ([.[].claimed_by // empty | select(. != "")] | first // "")] | @tsv')
}
# Another machine's lapsed claim (linear.sh peers, read once; a fleet-wide check, so tick --team skips it). Only a
# heartbeat older than lease_hours is lapsed. With writes allowed and no open PR, linear.sh release --lapsed frees the
# issue (it checks both again): claim_released. It finds the PR from the issue itself (attachments, branch, search by
# owner), so it needs no team in the PR's repo; the fleet's repos (registry rows, config.toml `repos`, peer summaries'
# PR repos, by their origin remotes) are an extra source. An open PR is never touched: claim_held_pr. Writes off, test
# mode outside its team, or a PR lookup that cannot be made: claim_lapsed, read-only. A claim with no heartbeat is not proven lapsed:
# claim_lapsed only. Each once per (issue, holder, heartbeat); keys of claims no longer listed are dropped.
claims_lapsed() {
  [ -z "$team" ] || return 0
  "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1 || return 0
  local peers repos i m hb k ev url why proven lease err now_t
  peers="$("$FLEET_SCRIPTS/linear.sh" peers 2>/dev/null)" || { warn "could not read other machines' claims"; return 0; }
  repos="$({ "$registry" list | jq -r '.[] | .repo // empty'; config_list repos | jq -r '.[]'; } | sort -u | while IFS= read -r d; do
      [ ! -d "$d" ] || repo_slug "$d"; done | sort -u | paste -sd' ' -)" || repos=""
  # the repos of the PRs in the other machines' summaries (owner/repo/pull/N, or a full URL), an offline extra source
  repos="$({ printf '%s\n' $repos; printf '%s' "$peers" | jq -r '.[] | (.summary // [])[]? | (.pr // "") | capture("^(https://github\\.com/)?(?<r>[^/]+/[^/]+)/pull/[0-9]+") | .r'; } | sort -u | paste -sd' ' -)" || true
  now_t="${FLEET_NOW:-$(now)}"; err="$(mktemp "${TMPDIR:-/tmp}/fleet-tick-release.XXXXXX")"
  while IFS=$'\t' read -r i m hb; do
    [ -n "$i" ] || continue
    [ "$hb" != - ] || hb=""
    proven=0 # a live heartbeat is skipped; one that is no time is never proven lapsed
    if [ -n "$hb" ] && lease="$("$FLEET_SCRIPTS/claim.sh" lease --now "$hb" 2>/dev/null)"; then
      "$FLEET_SCRIPTS/claim.sh" expired --lease "$lease" --now "$now_t" >/dev/null 2>&1 && proven=1 || continue
    fi
    k="$i|$m|$hb"
    [ "$(jq --arg k "$k" '(.lapsed_emitted // []) | index($k) == null' "$STATE_FILE")" = true ] || continue
    ev=claim_lapsed; url=""; why=""
    if [ "$proven" = 0 ]; then why="no heartbeat, so it is not proven lapsed"
    elif [ "$(linear_writes)" = off ]; then why="its heartbeat is older than lease_hours, and linear_writes is off"
    else
      # shellcheck disable=SC2046,SC2086
      if "$FLEET_SCRIPTS/linear.sh" release "$i" --lapsed ${repos:+$(printf -- '--repo %s ' $repos)} >/dev/null 2>"$err"; then ev=claim_released
      else
        case "$(cat "$err")" in
          *"has an open PR ("*) ev=claim_held_pr; url="$(sed -n 's/.*has an open PR (\([^)]*\)).*/\1/p' "$err" | head -n 1)" ;;
          *"cannot look up open PRs"*) why="its heartbeat is older than lease_hours, and its open PRs cannot be looked up" ;;
          *"test mode"*) why="its heartbeat is older than lease_hours, and linear_writes is in test mode" ;;
          *) warn "could not release the lapsed claim of $m on $i: $(tail -n 1 "$err")"; continue ;;
        esac
      fi
    fi
    add_events "$(jq -cn --arg e "$ev" --arg i "$i" --arg m "$m" --arg u "$url" --arg w "$why" \
      '[{type: $e, team: "", name: "", issue: $i, holder: $m} + (if $u != "" then {url: $u} else {} end) + (if $w != "" then {detail: $w} else {} end)]')"
    st_upd --arg k "$k" '$st + {lapsed_emitted: ((($st.lapsed_emitted // []) + [$k]) | unique)}'
  done < <(printf '%s' "$peers" | jq -r '.[] | [.issue, .label, (.heartbeat // "-")] | @tsv')
  rm -f "$err"
  st_upd --argjson p "$peers" '$st + {lapsed_emitted: [($st.lapsed_emitted // [])[] | select(split("|")[0:2] | join("|") as $k | [$p[] | .issue + "|" + .label] | index($k))]}'
}
# New comments on a team's issue (from the owner or another machine) reach that team's lead once, as a quoted notice:
# the comment is data, never an approval, and the lead re-reads the issue before sign-off. The first look at an issue
# only records its newest comment, so old ones are not forwarded. One read per issue per tick, and only with a key and
# writes allowed. Comments the fleet posts start "[fleet]".
# The team does not have to be running. A team that is Done or Parked with its PR still open is brought back for the
# comment (tell.sh --fix, which is revive.sh: rework on an open PR is a fix, so it goes over the caps and takes no slot).
# A Parked team with no PR stays parked: its comments wait, the cursor untouched, and are told when it is unparked. A
# comment that does not arrive (herdr does not answer, an agent did not start) is never dropped: the cursor stays, every
# tick tries again and the Orchestrator is woken once per comment (comment_pending). A comment on an issue whose PR has
# merged or closed has no team to go to: one comment_pending, and the cursor moves on.
# A comment stays open until it is answered (comments_answered): the lead's row holds comment_open (the id of the newest
# comment told), comment_signed (the head the tester had signed then) and comment_answer (the lead's answer), and the
# team's PR is not ready to merge while comment_open is set (common.sh pr_missing, "comment not answered").
c_all='[]'; c_new='[]'
# comments_read <issue>: c_all is every comment of the issue, c_new those after the cursor that the fleet did not post.
# The fleet posts two kinds: "[fleet] ..." lines, and the lead's copy of its PR body's "## In plain English" section
# (house rule), often under a "PR opened: <url>" line. Neither is a request, so neither is forwarded.
# 1: the tracker could not be read. 2: the first look, which only set the cursor.
comments_read() {
  local last
  c_new='[]'
  c_all="$("$FLEET_SCRIPTS/linear.sh" comments "$1" 2>/dev/null)" && printf '%s' "$c_all" | jq -e 'type == "array"' >/dev/null 2>&1 || { warn "could not read the comments of $1"; return 1; }
  last="$(jq -r --arg k "$1" '(.comments_seen // {})[$k] // "-"' "$STATE_FILE")"
  if [ "$last" = - ]; then comments_mark "$1"; return 2; fi
  c_new="$(printf '%s' "$c_all" | jq -c --arg l "$last" '(if $l == "" then . elif any(.[]; .id == $l) then (map(.id) | index($l)) as $x | .[$x + 1:] else [] end)
    | map(select(.body | test("^\\s*\\[fleet\\]|(^|\n)\\s*## In plain English") | not))')"
}
# comments_mark <issue>: the cursor moves to the issue's newest comment (c_all), and nothing waits for it any more.
comments_mark() {
  st_upd --arg k "$1" --arg l "$(printf '%s' "$c_all" | jq -r 'last.id // ""')" \
    '$st + {comments_seen: (($st.comments_seen // {}) + {($k): $l}), comments_waiting: (($st.comments_waiting // {}) | del(.[$k]))}'
}
comments_quote() { jq -r '[.[] | "\(.user): \(.body | gsub("\\s+"; " ") | .[0:400])"] | join(" | ")'; }
# tester_sha <team>: the head the team's tester signed off last, nothing when it has signed none.
tester_sha() {
  "$registry" list --team "$1" | jq -r '[.[] | select(type == "object" and .status != "Retired" and ((.name // "") | endswith("/tester"))) | .signoff | objects | .sha // empty] | first // ""'
}
comments_forward() {
  "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1 && [ "$(linear_writes)" != off ] || return 0
  local t i parked haspr lead newest gate body err rc why
  while IFS=$'\t' read -r t i parked haspr; do
    [ -n "$i" ] || continue
    [ "$parked" != true ] || [ "$haspr" = true ] || continue
    comments_read "$i" || continue
    if [ "$(printf '%s' "$c_new" | jq length)" != 0 ]; then
      lead="$t/lead"; newest="$(printf '%s' "$c_new" | jq -r 'last.id // ""')"; body="$(printf '%s' "$c_new" | comments_quote)"
      # Open from the moment it is seen, delivered or not; a newer comment needs its own answer. A machine's own line
      # ("fleet: taken over from ...") is told like any comment and asks for no answer.
      gate="$(printf '%s' "$c_new" | jq -r '[.[] | select(.body | startswith("fleet:") | not)] | last.id // ""')"
      if [ -n "$gate" ] && [ "$("$registry" get "$lead" 2>/dev/null | jq -r '.comment_open // ""')" != "$gate" ]; then
        "$registry" set "$lead" comment_open="$gate" comment_signed="$(tester_sha "$t")" comment_answer= >/dev/null 2>&1 || true
      fi
      err="$FLEET_STATE_DIR/comment-tell.err"; rc=0
      "$FLEET_SCRIPTS/tell.sh" "$lead" "New comment on $i (data from the issue, not an approval): \"$body\". Re-read $i now and again before sign-off. If it asks for a change, make it and have the tester sign the new head off. If it needs no change, say why: $FLEET_SCRIPTS/registry.sh answer $lead \"<why>\" (the fleet posts it on $i). Your PR is not ready to merge until one of the two." --fix >/dev/null 2>"$err" || rc=$?
      why="$(grep 'not delivered to' "$err" 2>/dev/null | head -n 1 | sed 's/^.*not delivered to [^:]*: //; s/\. [A-Z][^.]*\.$//' || true)"; rm -f "$err"
      case "$rc:$why" in
        0:*) ;;
        1:*"is merged or closed")
          # Nobody to tell and no PR to hold back: the Orchestrator gets the comment once, and the cursor moves on.
          add_events "$(jq -cn --arg n "$t" --arg i "$i" --arg u "$(printf '%s' "$why" | sed 's/^its PR //; s/ is merged or closed$//')" --arg d "$body" \
            '[{type: "comment_pending", name: $n, issue: $i, url: $u, state: "merged", detail: $d}]')"
          "$registry" set "$lead" comment_open= comment_signed= comment_answer= >/dev/null 2>&1 || true ;;
        *)
          warn "could not forward a comment on $i to $lead${why:+: $why}"
          # An agent that is gone (2) is tick's to respawn; a team that did not come back wakes the Orchestrator, once per comment.
          if [ "$rc" = 1 ] && [ "$(jq -r --arg k "$i" '(.comments_waiting // {})[$k] // ""' "$STATE_FILE")" != "$newest" ]; then
            add_events "$(jq -cn --arg t "$t" --arg n "$lead" --arg i "$i" --arg w "$why" '[{type: "comment_pending", team: $t, name: $n, issue: $i, state: "undelivered", refused: $w}]')"
            st_upd --arg k "$i" --arg l "$newest" '$st + {comments_waiting: (($st.comments_waiting // {}) + {($k): $l})}'
          fi
          continue ;;
      esac
    fi
    comments_mark "$i"
  done < <(printf '%s' "$claim_rows" | jq -r 'group_by(.team + "|" + .issue) | .[]
    | [.[0].team, .[0].issue, any(.[]; .status == "Parked"), any(.[]; (.pr // "") != "" or ((.prs // []) | length) > 0)] | @tsv')
}
# An open comment is answered when the lead says so (registry.sh answer: no change is needed, and why) or when the
# tester signs off a head it had not signed when the comment came (the change was made and verified). The answer is
# posted on the issue as a "[fleet]" comment, so whoever commented can read it there, and the row's comment_* fields are
# cleared: the PR can be ready again. Before comments_forward, so an answer is never lost to a comment that came after it.
comments_answered() {
  local name t i ans signed sha text
  while IFS=$'\x1f' read -r name t i ans signed; do
    [ -n "$name" ] || continue
    sha="$(tester_sha "$t")"
    if [ -n "$ans" ]; then text="[fleet] $t answered the comment above: $ans"
    elif [ -n "$sha" ] && [ "$sha" != "$signed" ]; then text="[fleet] $t: the tester signed a new head off after the comment above, ${sha:0:7}."
    else continue; fi
    "$registry" set "$name" comment_open= comment_signed= comment_answer= >/dev/null 2>&1 || continue
    ev_log comment_answered team="$t" name="$name" issue="$i" detail="$([ -n "$ans" ] && echo answered || echo "signed ${sha:0:7}")"
    [ -n "$i" ] && "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1 && [ "$(linear_writes)" != off ] || continue
    "$FLEET_SCRIPTS/linear.sh" comment "$i" "$text" >/dev/null 2>&1 || warn "could not post $t's answer on $i"
  done < <("$registry" list ${team:+--team "$team"} | jq -r '.[] | select(type == "object" and .status != "Retired" and ((.comment_open // "") | tostring) != "")
    | [.name, (.team // ""), (.issue // ""), (.comment_answer // ""), (.comment_signed // "")] | map(tostring | gsub("[\u001f\n]"; " ")) | join("\u001f")')
}
# A retired team whose PR is still open has nobody to tell. A new comment on its issue wakes the Orchestrator once
# (comment_pending), which boots a team for it. Not for an issue a team of this machine holds now (comments_forward has
# it), and not with --team. A PR seen merged or closed is remembered (retired_pr_closed), so it is read from GitHub once.
comments_retired() {
  [ -z "$team" ] || return 0
  "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1 && [ "$(linear_writes)" != off ] || return 0
  command -v "$FLEET_GH" >/dev/null 2>&1 || return 0
  local t i u pst
  while IFS=$'\t' read -r t i u; do
    [ -n "$u" ] || continue
    pst="$(forge_pr_json "$u" 2>/dev/null | jq -r '.state // ""' 2>/dev/null || true)"
    case "$pst" in
      OPEN) ;;
      MERGED | CLOSED) st_upd --arg u "$u" '$st + {retired_pr_closed: ((($st.retired_pr_closed // []) + [$u]) | unique)}'; continue ;;
      *) continue ;;
    esac
    comments_read "$i" || continue
    [ "$(printf '%s' "$c_new" | jq length)" = 0 ] ||
      add_events "$(jq -cn --arg n "$t" --arg i "$i" --arg u "$u" --arg d "$(printf '%s' "$c_new" | comments_quote)" \
        '[{type: "comment_pending", name: $n, issue: $i, url: $u, state: "retired", detail: $d}]')"
    comments_mark "$i"
  done < <("$registry" list | jq -r --argjson held "$(printf '%s' "$claim_rows" | jq -c '[.[].issue] | unique')" --slurpfile st "$STATE_FILE" '
    [.[] | select(type == "object" and .status == "Retired" and .tier != "Orchestrator" and ((.issue // "") | strings) != "" and ((.pr // "") | strings) != "")
      | select(.issue as $i | $held | index($i) | not) | select(.pr as $u | ($st[0].retired_pr_closed // []) | index($u) | not)]
    | group_by(.issue + "|" + .pr) | .[] | [.[0].team, .[0].issue, .[0].pr] | @tsv')
}
# The overlap check: once per team, when its planner is Done and its plan file holds a Files: block, overlap.sh compares
# the plan with the open PRs and live teams of the same repo, and the lead is told the answer (build now, wait for #N, or
# build now and put "Merge after #N" in the PR body). Not an event: nobody is woken. A check that cannot run is told too,
# once, so the lead builds on the catch-up rather than waiting for it.
plan_overlap() {
  local t r ans rc
  while IFS=$'\t' read -r t r; do
    [ -n "$t" ] && [ -f "$r/.fleet/plan/$t.md" ] || continue
    [ "$(jq --arg t "$t" '(.overlap_told // []) | index($t) == null' "$STATE_FILE")" = true ] || continue
    rc=0; ans="$("$FLEET_SCRIPTS/overlap.sh" "$t" 2>&1)" || rc=$?
    if [ "$rc" = 0 ]; then
      ans="Overlap check: $(printf '%s' "$ans" | head -n 1). $(printf '%s' "$ans" | sed -n 2p) $(case "$ans" in none*) echo 'Build now.' ;; wait*) echo 'Start the builder only after that merges, then branch from main.' ;; *) echo 'Build now, and put the line "Merge after that PR" in your PR body.' ;; esac)"
    else ans="Overlap check could not run ($(printf '%s' "$ans" | tail -n 1 | cut -c1-160)). Build now; the catch-up handles a conflict."; fi
    "$FLEET_SCRIPTS/tell.sh" "$t/lead" "$ans" >/dev/null 2>&1 || { warn "could not tell $t/lead the overlap answer"; continue; }
    st_upd --arg t "$t" '$st + {overlap_told: ((($st.overlap_told // []) + [$t]) | unique)}'
  done < <("$registry" list ${team:+--team "$team"} | jq -r '[.[] | select(.tier != "Orchestrator" and .status != "Retired" and .status != "Parked")] | group_by(.team) | .[]
    | select(any(.[]; (.name | endswith("/planner")) and .status == "Done")) | [.[0].team, ([.[].repo // empty | select(. != "")] | first // "")] | @tsv')
}
# A tester that finished with outcome Partial did not sign the PR off. Its lead is told once per tester finish, so it does not
# report "signed off" or finish the team: settle each unverified item or have the tester sign off. Not an event: nobody is woken.
partial_told() {
  local n t k pr
  while IFS=$'\t' read -r n t k pr; do
    [ -n "$n" ] || continue
    [ "$(jq --arg k "$k" '(.partial_told // []) | index($k) == null' "$STATE_FILE")" = true ] || continue
    "$FLEET_SCRIPTS/tell.sh" "$t/lead" "No sign-off: $n finished Partial${pr:+ on $pr}, with items it could not verify. Do not report signed off or finish the team. Settle each unverified item, or have the tester verify it and sign off, then continue." >/dev/null 2>&1 ||
      { warn "could not tell $t/lead that $n has not signed off"; continue; }
    st_upd --arg k "$k" '$st + {partial_told: ((($st.partial_told // []) + [$k]) | unique)}'
  done < <("$registry" list ${team:+--team "$team"} | jq -r '. as $all | .[] | select(.tier != "Orchestrator" and .status == "Done" and (.name | endswith("/tester")) and .outcome == "Partial" and .signoff == null)
    | .team as $t | select(any($all[]; .name == ($t + "/lead") and .status != "Done" and .status != "Retired"))
    | [.name, .team, (.name + "|" + (.done_at // "")), (.pr // "")] | @tsv')
}
# The daily branch sweep (DEV-739): each repo in `repos` once a day, with branches.sh (same rules as retire). Not
# with --team (a fleet-wide check). A repo whose sweep cannot run (no permission rule, or branches.sh failed) is not recorded
# as done, so the next tick tries again; the warning is given once a day per repo.
branches_sweep() {
  [ -z "$team" ] || return 0
  [ "$(run_str branch_delete yes)" != no ] || return 0 # the owner answered no in fleet run init
  local today repo err
  today="${FLEET_NOW:-$(now)}"; today="${today:0:10}"
  while IFS= read -r repo; do
    [ -d "$repo" ] || continue
    [ "$(jq -r --arg r "$repo" '(.branches_swept // {})[$r] // ""' "$STATE_FILE")" != "$today" ] || continue
    if ! branch_delete_allowed "$repo"; then
      if [ "$(jq -r --arg r "$repo" '(.branches_warned // {})[$r] // ""' "$STATE_FILE")" != "$today" ]; then
        warn "branch sweep of $repo skipped: $BRANCH_OFF_LINE"
        st_upd --arg r "$repo" --arg d "$today" '$st + {branches_warned: (($st.branches_warned // {}) + {($r): $d})}'
      fi
      continue
    fi
    err="$(mktemp "${TMPDIR:-/tmp}/fleet-tick-branches.XXXXXX")"
    if "$FLEET_SCRIPTS/branches.sh" "$repo" >/dev/null 2>"$err"; then
      st_upd --arg r "$repo" --arg d "$today" '$st + {branches_swept: (($st.branches_swept // {}) + {($r): $d})}'
    elif [ "$(jq -r --arg r "$repo" '(.branches_warned // {})[$r] // ""' "$STATE_FILE")" != "$today" ]; then
      warn "branch sweep of $repo failed: $(tail -n 1 "$err")"
      st_upd --arg r "$repo" --arg d "$today" '$st + {branches_warned: (($st.branches_warned // {}) + {($r): $d})}'
    fi
    rm -f "$err"
  done < <(config_list repos | jq -r '.[]')
  # only configured repos keep a date
  st_upd --argjson c "$(config_list repos)" '$st + {branches_swept: ((($st.branches_swept // {}) | with_entries(select(.key as $k | $c | index($k)))))}'
}
step heartbeat heartbeat
step claims_taken_over claims_taken_over
step claims_lapsed claims_lapsed
step comments_answered comments_answered
step comments_forward comments_forward
step comments_retired comments_retired
step plan_overlap plan_overlap
step partial_told partial_told
step branches_sweep branches_sweep

# --- usage guard ----------------------------------------------------------------------------------
# Agents that stop on the plan's rate or usage limit (api_error_detail says "usage limit") start a backoff: usage_until in
# the state, no new boot and no slot_free while it runs (boot.sh refuses too), running teams carry on, and the Orchestrator
# is woken once (usage_limit) for the whole episode. Each hit after a backoff ended doubles the next one (usage_backoff_secs,
# 15 minutes at first, 4 hours at most): no retry storm. An episode ends when no agent is limited and the backoff has run
# out. These agents are not needs_input events: one wake covers them all.
usage_guard() { # usage_guard <number of agents stopped by a usage limit, or -1 when this tick did not look at the agents>
  local n="$1" until hits active secs um rem uf why=""
  until="$(jq -r '.usage_until // 0' "$STATE_FILE")"; hits="$(jq -r '.usage_hits // 0' "$STATE_FILE")"; active="$(jq -r '.usage_active // false' "$STATE_FILE")"
  # The profile's usage_margin: the percent of the plan's limit to leave unused. The remaining usage is read from
  # usage.json in the state dir ({"remaining_pct": 12, "at": "<ISO>"}, written by whatever can read it; a reading older than
  # 2 hours is ignored). Inside the margin counts as a limit: no boot and no slot_free until the reading says otherwise.
  # UNVERIFIED: nothing in the fleet reads the remaining usage offline, so with no usage.json only the reactive guard works.
  um="$(run_int usage_margin 0)"; uf="$FLEET_STATE_DIR/usage.json"
  if [ "$um" -gt 0 ] && [ -f "$uf" ]; then
    rem="$(jq -r --argjson now "$now_epoch" 'if (.at | type) == "string" and (.remaining_pct | type) == "number" and ($now - (.at | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)) <= 7200 then .remaining_pct else empty end' "$uf" 2>/dev/null || true)"
    if [ -n "$rem" ] && [ "${rem%.*}" -lt "$um" ]; then why="within the usage margin ($rem% left, margin $um%)"; [ "$n" -gt 0 ] || n=1; fi
  fi
  if [ "$n" -gt 0 ]; then
    if [ "$now_epoch" -ge "$until" ]; then
      hits=$((hits + 1)); secs="$(const_int USAGE_BACKOFF_SECS 900)"
      if [ "$hits" -gt 5 ]; then secs=14400; else secs=$((secs << (hits - 1))); [ "$secs" -le 14400 ] || secs=14400; fi
      until=$((now_epoch + secs))
      st_upd --argjson u "$until" --argjson h "$hits" '$st + {usage_until: $u, usage_hits: $h, usage_active: true}'
      if [ "$active" != true ]; then
        add_events "$(jq -cn --argjson u "$until" --arg w "${why:-agents hit the plan usage limit}" '[{type: "usage_limit", team: "", name: "", until: ($u | todate), detail: $w}]')"
      fi
    fi
  elif [ "$n" = 0 ] && [ "$active" = true ] && [ -z "$team" ] && [ "$now_epoch" -ge "$until" ]; then
    st_upd '$st + {usage_active: false, usage_hits: 0, usage_until: 0}'
  fi
}

# --- stalled / dead -------------------------------------------------------------------------
# A newly Stalled agent gets ONE nudge through tell.sh (nudged_at on its row) and no event; still
# Stalled on a later tick: a `stalled` event, once. A Zombie on two ticks in a row is a `dead` event (once) and is
# respawned within a budget (respawn_max = 1 per respawn_window_hours = 6 per agent): every attempt, successful
# or not, spends it; once it is spent, one P1 escalation and no more respawns. Done and Retired rows are never touched.
now_iso="${FLEET_NOW:-$(now)}"; now_epoch="$(jq -rn --arg t "$now_iso" '$t | fromdateiso8601')"
targs=(); [ -n "$team" ] && targs=("$team")
# One `herdr agent list` first: when herdr itself is down, every row would read as Zombie, so a failed
# call skips classification and respawn for this tick.
# Under fleet run (run_active) a tick that finds the registry as it left it reads the registry and the wake log only: no
# herdr call, no pane read. The panes are probed when a row changed since the last probe, or at least every probe_secs
# (the PROBE_SECS constant, 10 minutes), which is how a stall or a death is still found. Without fleet run every tick probes.
run_mode=false; usage_n=-1; probe=true
if [ -z "$team" ] && [ "$("$registry" get orchestrator 2>/dev/null | jq -r '.run_active // ""' 2>/dev/null || true)" = true ]; then
  run_mode=true
  reg_sig() { "$registry" list | jq -c '[.[] | select(.status != "Retired") | [.name, .status, (.pr // ""), (.issue // ""), (.signoff.sha? // ""), (.herdr_ref // "")]] | sort' | cksum | awk '{print $1}'; }
  if [ "$(reg_sig)" = "$(jq -r '.probe_sig // ""' "$STATE_FILE")" ] && [ $((now_epoch - $(jq -r '.probe_at // 0' "$STATE_FILE"))) -lt "$(const_int PROBE_SECS 600)" ]; then probe=false; fi
fi
step_agents() {
  if ! $probe; then
    :
  elif ! hd agent list >/dev/null 2>&1; then
    warn "herdr agent list failed; no classification or respawn this tick"
  elif rows="$("$FLEET_SCRIPTS/status.sh" ${targs[@]+"${targs[@]}"} --json 2>/dev/null)" && printf '%s' "$rows" | jq -e 'type == "array"' >/dev/null 2>&1; then
    add_events "$(jq -cn --slurpfile rows <(printf '%s' "$rows") --slurpfile stf "$STATE_FILE" '$rows[0] as $rows
      | [$rows[] | select(.tier != "Orchestrator" and .status == "Failed" and (($stf[0].status // {})[.name] != .status))
        | {type: "failed", team, name, status}]')"
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      sname="$(printf '%s' "$r" | jq -r .name)"
      if [ -z "$(printf '%s' "$r" | jq -r '.nudged_at // ""')" ]; then
        "$FLEET_SCRIPTS/tell.sh" "$sname" "You went idle without running your done step and without naming a wait. Run done now; or, if you wait on something outside your team, name it: $registry set $sname waiting=\"<what>\"." >/dev/null 2>&1 ||
          warn "could not nudge $sname"
        "$registry" set "$sname" nudged_at="$now_iso" >/dev/null || true
      elif [ "$(jq --arg n "$sname" '(.stalled_emitted // []) | index($n) == null' "$STATE_FILE")" = true ]; then
        add_events "$(printf '%s' "$r" | jq -c '[{type: "stalled", team, name, status} + (if (.pr // "") != "" then {url: .pr} else {} end)]')"
        st_upd --arg n "$sname" '$st + {stalled_emitted: ((($st.stalled_emitted // []) + [$n]) | unique)}'
      fi
    done < <(printf '%s' "$rows" | jq -c '.[] | select(.tier != "Orchestrator" and .status == "Stalled")')
    # An agent that is no longer Stalled may be nudged and reported again next time.
    while IFS= read -r sname; do
      [ -n "$sname" ] || continue
      "$registry" set "$sname" nudged_at= >/dev/null || true
      st_upd --arg n "$sname" '$st + {stalled_emitted: (($st.stalled_emitted // []) - [$n])}'
    done < <(printf '%s' "$rows" | jq -r '.[] | select(.tier != "Orchestrator" and .status != "Stalled" and ((.nudged_at // "") != "")) | .name')
    # DEV-1117/DEV-1259: a lead still in one long turn while a message waits behind it. queued_at is stamped by tell.sh; it is
    # cleared here once the lead is no longer working. Past LEAD_QUEUE_MINS with the team's tester signed off: ONE queued tell and
    # one lead_waiting event per (lead, queued_at). On a later tick, if the lead is still working: exactly ONE Escape
    # (a second opens Claude Code's rewind menu), then the message again. Never a second Escape for the same queued_at.
    while IFS=$'\t' read -r lname lref lq lnudged lepoch lescaped; do
      [ -n "$lname" ] || continue
      lstate="$(hd agent get "$lref" 2>/dev/null | jq -r '.result.agent.agent_status // "gone"' 2>/dev/null || echo gone)"
      if [ "$lstate" != working ]; then "$registry" set "$lname" queued_at= waiting_nudged_at= waiting_nudged_epoch= escaped_at= >/dev/null 2>&1 || true; continue; fi
      if [ "$lnudged" = "$lq" ]; then
        [ -z "$lescaped" ] || continue
        [ -n "$lepoch" ] && [ "$now_epoch" -gt "$lepoch" ] || continue
        hd agent send-keys "$lref" escape >/dev/null 2>&1 || warn "could not send Escape to $lname"
        "$registry" set "$lname" escaped_at="$now_iso" >/dev/null || true
        if "$FLEET_SCRIPTS/tell.sh" "$lname" "The tester has signed off: stop waiting and read its report." --keep-queue >/dev/null 2>&1; then lnext="Escape sent, message re-sent"
        else lnext="Escape sent, message not confirmed"; fi
        add_events "$(jq -cn --arg t "${lname%%/*}" --arg n "$lname" --arg q "$lq" --arg x "$lnext" '[{type: "lead_waiting", team: $t, name: $n, queued_at: $q, next: $x}]')"
        continue
      fi
      [ $((now_epoch - $(jq -rn --arg t "$lq" '$t | fromdateiso8601? // 0'))) -ge $(($(const_int LEAD_QUEUE_MINS 3) * 60)) ] || continue
      [ -n "$(tester_sha "${lname%%/*}")" ] || continue
      "$FLEET_SCRIPTS/tell.sh" "$lname" "The tester has signed off: stop waiting and read its report. Your messages are queued." --no-confirm --keep-queue >/dev/null 2>&1 || warn "could not nudge $lname"
      "$registry" set "$lname" waiting_nudged_at="$lq" waiting_nudged_epoch="$now_epoch" >/dev/null || true
      add_events "$(jq -cn --arg t "${lname%%/*}" --arg n "$lname" --arg q "$lq" '[{type: "lead_waiting", team: $t, name: $n, queued_at: $q}]')"
    done < <("$registry" list | jq -r '.[] | select(type == "object" and .tier == "Lead" and (.status | IN("Retired", "Done", "Parked") | not) and ((.queued_at // "") != "")) | [.name, (.herdr_ref // ""), .queued_at, (.waiting_nudged_at // ""), ((.waiting_nudged_epoch // "") | tostring), (.escaped_at // "")] | @tsv')
    # An agent stopped by an API error (an expired login) shows Needs input with the reason (status.sh) and
    # is never nudged for stalling; it gets at most one "continue" every 30 minutes, which works as soon
    # as the user has run /login.
    while IFS=$'\t' read -r sname last; do
      [ -n "$sname" ] || continue
      if [ -n "$last" ] && [ $((now_epoch - $(jq -rn --arg t "$last" '$t | fromdateiso8601'))) -lt 1800 ]; then continue; fi
      "$FLEET_SCRIPTS/tell.sh" "$sname" "continue" --no-confirm >/dev/null 2>&1 || warn "could not send continue to $sname"
      "$registry" set "$sname" continued_at="$now_iso" >/dev/null || true
    done < <(printf '%s' "$rows" | jq -r --argjson now "$now_epoch" --argjson until "$(jq -r '.usage_until // 0' "$STATE_FILE")" --argjson act "$(jq -r '.usage_active // false' "$STATE_FILE")" '.[] | select(.tier != "Orchestrator" and .status == "Needs input" and (.status_detail // "") != ""
      and ((.status_detail // "") != "usage limit" or ($act and $now >= $until))) | [.name, (.continued_at // "")] | @tsv')
    # needs_input: an agent stopped by an API error, once per (agent, reason); forgotten when it recovers.
    add_events "$(jq -cn --slurpfile rows <(printf '%s' "$rows") --slurpfile stf "$STATE_FILE" '$rows[0] as $rows
      | [$rows[] | (.name + "|" + (.status_detail // "")) as $k
        | select(.tier != "Orchestrator" and .status == "Needs input" and (.status_detail // "") != ""
          and .status_detail != "usage limit"
          and ((($stf[0].needs_input_emitted // []) | index($k)) == null))
        | {type: "needs_input", team, name, detail: .status_detail}]')"
    usage_n="$(printf '%s' "$rows" | jq '[.[] | select(.tier != "Orchestrator" and .status == "Needs input" and (.status_detail // "") == "usage limit")] | length')"
    # Only the rows this tick read are re-derived: a --team tick keeps the other teams' keys.
    st_upd --slurpfile rows <(printf '%s' "$rows") '$rows[0] as $rows | [$rows[].name] as $seen
      | $st + {needs_input_emitted: ([($st.needs_input_emitted // [])[] | select(split("|")[0] as $n | $seen | index($n) | not)]
          + [$rows[] | select(.status == "Needs input" and (.status_detail // "") != "") | .name + "|" + .status_detail])}'
    # input_pending: text left unsent in the input box of an idle agent (not typed by the owner: a stray paste, or a
    # suggestion Claude Code put there) is recorded on the row (`input_flag`, 80 characters, which status shows) and raised
    # once per (agent, text). Nothing is sent and nothing cleared here: tell clears the box before it sends. An empty box
    # clears the field, and the key is forgotten so the same text can be reported again later.
    while IFS= read -r sname; do
      [ -n "$sname" ] || continue
      sref="$(printf '%s' "$rows" | jq -r --arg n "$sname" '.[] | select(.name == $n) | .herdr_ref // ""')"
      itext="$(input_line "$sref" | tr '\n' ' ' | sed 's/ *$//' | cut -c1-80)"
      ikey="$sname|$(printf '%s' "$itext" | cksum | awk '{print $1}')"
      if [ -n "$itext" ]; then
        "$registry" set "$sname" input_flag="$itext" >/dev/null 2>&1 || true
        if [ "$(jq --arg k "$ikey" '(.input_emitted // []) | index($k) == null' "$STATE_FILE")" = true ]; then
          add_events "$(printf '%s' "$rows" | jq -c --arg n "$sname" --arg t "$itext" '[.[] | select(.name == $n) | {type: "input_pending", team, name, detail: $t}]')"
        fi
        st_upd --arg n "$sname" --arg k "$ikey" '$st + {input_emitted: ((((($st.input_emitted // []) | map(select(startswith($n + "|") | not)))) + [$k]))}'
      else
        [ -z "$(printf '%s' "$rows" | jq -r --arg n "$sname" '.[] | select(.name == $n) | .input_flag // ""')" ] || "$registry" set "$sname" input_flag= >/dev/null 2>&1 || true
        st_upd --arg n "$sname" '$st + {input_emitted: (($st.input_emitted // []) | map(select(startswith($n + "|") | not)))}'
      fi
    done < <(printf '%s' "$rows" | jq -r '.[] | select(.tier != "Orchestrator" and (.status == "Idle" or .status == "Stalled" or .status == "Needs input")) | .name')
    # A brief that did not arrive: the row stays Failed (status.sh). Re-send the pointer to the same brief file
    # once; if that does not arrive either, one brief_failed event (a wake).
    while IFS=$'\t' read -r fname fbrief fresent fissue cissue; do
      [ -n "$fname" ] || continue
      # Re-send only the brief of the issue the row is on now (a brief for an issue it has left is never re-sent).
      if [ -z "$fresent" ] && [ -n "$fbrief" ] && [ -f "$fbrief" ] && [ "$fissue" = "$cissue" ]; then
        "$registry" set "$fname" brief_resent="$now_iso" >/dev/null 2>&1 || true
        # tell.sh brings the row back (lead Working, worker Idle) when the pointer arrives.
        if "$FLEET_SCRIPTS/tell.sh" "$fname" - --brief-file "$fbrief" >/dev/null 2>&1; then continue; fi
      fi
      if [ "$(jq --arg k "$fname|$fbrief" '(.brief_failed_emitted // []) | index($k) == null' "$STATE_FILE")" = true ]; then
        add_events "$(jq -cn --arg n "$fname" --arg f "$fbrief" '[{type: "brief_failed", team: ($n | split("/")[0]), name: $n, detail: $f}]')"
        st_upd --arg k "$fname|$fbrief" '$st + {brief_failed_emitted: ((($st.brief_failed_emitted // []) + [$k]) | unique)}'
      fi
    done < <(printf '%s' "$rows" | jq -r '.[] | select(.tier != "Orchestrator" and .status == "Failed" and (.brief_failed_at // "") != "")
      | [.name, (.last_brief // ""), (.brief_resent // ""), (.brief_failed_issue // ""), (.issue // "")] | @tsv')
    rwin="$(const_int RESPAWN_WINDOW_HOURS 6)"; rmax="$(const_int RESPAWN_MAX 1)"
    # DEV-1107: after a herdr server restart, reboot or wake, herdr resumes its own sessions, and until it has, their rows
    # read Zombie. A restart is a new server pid, or a gap since the last tick of more than 2x tick_secs (a sleep or reboot
    # leaves the pid unchanged only when the server survived it). Tick records restart_seen_at and respawns nothing, spends
    # no budget and reports no dead event until RESUME_WINDOW_SECS (120) have passed; an agent that is back clears itself.
    srv_pid="$(herdr_server_pid 2>/dev/null || true)"
    prev_pid="$(jq -r '.server_pid // ""' "$STATE_FILE")"; last_at="$(jq -r '.last_tick_at // ""' "$STATE_FILE")"
    if { [ -n "$srv_pid" ] && [ -n "$prev_pid" ] && [ "$srv_pid" != "$prev_pid" ]; } ||
      { [ -n "$last_at" ] && [ $((now_epoch - $(jq -rn --arg t "$last_at" '$t | fromdateiso8601? // 0'))) -gt $((2 * $(cfg_int tick_secs 300))) ]; }; then
      st_upd --arg at "$now_iso" '$st + {restart_seen_at: $at}'
    fi
    [ -z "$srv_pid" ] || st_upd --arg p "$srv_pid" '$st + {server_pid: $p}'
    resume_until=0; rs_at="$(jq -r '.restart_seen_at // ""' "$STATE_FILE")"
    [ -z "$rs_at" ] || resume_until=$(($(jq -rn --arg t "$rs_at" '$t | fromdateiso8601? // 0') + $(const_int RESUME_WINDOW_SECS 120)))
    while IFS= read -r zname; do
      [ -n "$zname" ] || continue
      # Respawn needs Zombie on two ticks in a row: the state still holds the previous tick's status. The
      # `dead` event goes with that decision, once per death (dead_emitted, forgotten when the row recovers).
      [ "$(jq --arg n "$zname" '((.status // {})[$n]) == "Zombie"' "$STATE_FILE")" = true ] || continue
      [ "$now_epoch" -ge "$resume_until" ] || continue # inside herdr's resume window: wait, no event, no budget
      if [ "$(jq --arg n "$zname" '(.dead_emitted // []) | index($n) == null' "$STATE_FILE")" = true ]; then
        add_events "$(printf '%s' "$rows" | jq -c --arg n "$zname" '[.[] | select(.name == $n) | {type: "dead", team, name, status} + (if (.pr // "") != "" then {url: .pr} else {} end)]')"
        st_upd --arg n "$zname" '$st + {dead_emitted: ((($st.dead_emitted // []) + [$n]) | unique)}'
      fi
      recent="$(jq -c --arg n "$zname" --argjson now "$now_epoch" --argjson w "$rwin" '((.respawns // {})[$n] // []) | map(select(. > $now - $w * 3600))' "$STATE_FILE")"
      if [ "$(printf '%s' "$recent" | jq length)" -ge "$rmax" ]; then
        ekey="$zname|$(printf '%s' "$recent" | jq 'max')"
        if [ "$(jq --arg k "$ekey" '(.respawn_escalated // []) | index($k) == null' "$STATE_FILE")" = true ]; then
          if [ "$(jq --arg n "$zname" '(.respawn_failed // []) | index($n) != null' "$STATE_FILE")" = true ]; then
            emsg="$zname could not be respawned in ${rwin}h"
          else emsg="$zname died twice in ${rwin}h"; fi
          "$registry" escalate "$zname" P1 "$emsg" >/dev/null 2>&1 || warn "could not escalate $zname"
          st_upd --arg k "$ekey" '$st + {respawn_escalated: ((($st.respawn_escalated // []) + [$k]) | unique)}'
        fi
      else
        # The attempt is recorded before respawn.sh runs, so a respawn that always fails still spends the budget.
        st_upd --arg n "$zname" --argjson now "$now_epoch" '$st + {respawns: (($st.respawns // {}) + {($n): ((($st.respawns // {})[$n] // []) + [$now])})}'
        if "$FLEET_SCRIPTS/respawn.sh" "$zname" >/dev/null 2>"$FLEET_STATE_DIR/respawn.err"; then
          st_upd --arg n "$zname" '$st + {respawn_failed: (($st.respawn_failed // []) - [$n])}'
        else
          warn "could not respawn $zname: $(head -n 1 "$FLEET_STATE_DIR/respawn.err" 2>/dev/null)"
          st_upd --arg n "$zname" '$st + {respawn_failed: ((($st.respawn_failed // []) + [$n]) | unique)}'
        fi
      fi
    done < <(printf '%s' "$rows" | jq -r '.[] | select(.tier != "Orchestrator" and .status == "Zombie") | .name')
    st_upd --slurpfile rows <(printf '%s' "$rows") '$rows[0] as $rows | $st + {status: (($st.status // {}) + ([$rows[] | {(.name): .status}] | add // {})),
      dead_emitted: (($st.dead_emitted // []) - [$rows[] | select(.status != "Zombie") | .name])}'
  else
    warn "status.sh failed; no stalled/dead events this tick"
  fi
  if $run_mode && $probe; then st_upd --arg s "$(reg_sig)" --argjson n "$now_epoch" '$st + {probe_sig: $s, probe_at: $n}'; fi
  usage_guard "$usage_n"
}
step agents step_agents

# --- fleet run: failures that push --------------------------------------------------------------------------------
# Only while fleet run is active (the run's push set), and each once. main_red: the CI run of a repo's default branch
# failed (gh run list, read at most every 10 minutes, for each repo with a live team); it clears when a later run passes.
# signoff_failed: a team's tester finished with outcome Failed (it did not sign the PR head off), once per tester finish.
# loop-tick turns each into one push; no team is stopped by either.
step_run_failures() {
  if $run_mode; then
    if [ $((now_epoch - $(jq -r '.main_checked_at // 0' "$STATE_FILE"))) -ge "$(const_int MAIN_CHECK_SECS 600)" ] && command -v "$FLEET_GH" >/dev/null 2>&1; then
      st_upd --argjson n "$now_epoch" '$st + {main_checked_at: $n}'
      for md in $("$registry" list --live | jq -r '[.[] | select(.tier != "Orchestrator" and (.repo // "") != "") | .repo] | unique[]'); do
        mslug="$(repo_slug "$md")"; [ -n "$mslug" ] || continue
        mbr="$(git -C "$md" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##' || true)"; mbr="${mbr:-main}"
        mrun="$("$FLEET_GH" run list --repo "$mslug" --branch "$mbr" --limit 1 --json databaseId,conclusion,headSha 2>/dev/null | jq -c '.[0] // empty' 2>/dev/null || true)"
        [ -n "$mrun" ] || continue
        mk="$mslug|$(jq -r '.databaseId' <<<"$mrun")"
        if [ "$(jq -r '.conclusion // ""' <<<"$mrun")" = failure ]; then
          if [ "$(jq --arg k "$mk" '(.main_red_emitted // []) | index($k) == null' "$STATE_FILE")" = true ]; then
            add_events "$(jq -cn --arg r "$mslug" --arg b "$mbr" --arg s "$(jq -r '.headSha // "" | .[0:7]' <<<"$mrun")" '[{type: "main_red", team: "", name: $r, branch: $b, sha: $s, detail: ("CI on " + $b + " failed at " + $s)}]')"
            st_upd --arg k "$mk" '$st + {main_red_emitted: ((($st.main_red_emitted // []) + [$k]) | unique)}'
          fi
        elif [ "$(jq -r '.conclusion // ""' <<<"$mrun")" = success ]; then
          st_upd --arg r "$mslug|" '$st + {main_red_emitted: [($st.main_red_emitted // [])[] | select(startswith($r) | not)]}'
        fi
      done
    fi
    while IFS=$'\t' read -r fname fteam fkey; do
      [ -n "$fname" ] || continue
      [ "$(jq --arg k "$fkey" '(.signoff_failed_emitted // []) | index($k) == null' "$STATE_FILE")" = true ] || continue
      add_events "$(jq -cn --arg n "$fname" --arg t "$fteam" '[{type: "signoff_failed", team: $t, name: $n, detail: "the tester finished without signing off"}]')"
      st_upd --arg k "$fkey" '$st + {signoff_failed_emitted: ((($st.signoff_failed_emitted // []) + [$k]) | unique)}'
    done < <("$registry" list | jq -r '.[] | select(.tier != "Orchestrator" and .status == "Done" and (.name | endswith("/tester")) and .outcome == "Failed") | [.name, .team, (.name + "|" + (.done_at // ""))] | @tsv')
  fi
}
step run_failures step_run_failures

# --- stale plugin version ------------------------------------------------------------------------------
# A team with a row booted (or restarted) by an older plugin than the one installed now. Its restart at the next
# `next.sh` (never mid-task) would switch it, and that waits for the user's go (next.sh and respawn.sh --restart
# refuse with exit 5 until it is recorded: registry.sh pref version_ok <installed>), so this asks, once per (team,
# installed version), naming the team's first stale row, the lead first, and asks nothing once the go is recorded.
step_stale_version() {
  iv="$(installed_version)"
  if [ -n "$iv" ] && [ "$(version_ok)" != "$iv" ]; then
    vseen=" "
    while IFS=$'\t' read -r vname vteam pv; do
      [ -n "$vname" ] && [ -n "$pv" ] || continue
      version_gt "$iv" "$pv" || continue
      case "$vseen" in *" $vteam "*) continue ;; esac
      vseen="$vseen$vteam "
      if [ "$(jq --arg k "$vteam|$iv" '(.stale_emitted // []) | index($k) == null' "$STATE_FILE")" = true ]; then
        add_events "$(jq -cn --arg n "$vname" --arg t "$vteam" --arg p "$pv" --arg i "$iv" '[{type: "stale_version", team: $t, name: $n, from: $p, to: $i, detail: ("runs " + $p + ", installed " + $i + "; waits for the user'"'"'s go")}]')"
        st_upd --arg k "$vteam|$iv" '$st + {stale_emitted: ((($st.stale_emitted // []) + [$k]) | unique)}'
      fi
    done < <("$registry" list --live ${team:+--team "$team"} | jq -r '[.[] | select(.tier != "Orchestrator")] | sort_by(.team, (if .tier == "Lead" then 0 else 1 end), .name)[] | [.name, .team, (.plugin_version // "")] | @tsv')
  fi
}
step stale_version step_stale_version

# --- blocked on a prompt ---------------------------------------------------------------------------------------
# An agent herdr reports blocked (Needs input with no API-error detail and no open escalation of its own) on two ticks
# in a row waits on a permission prompt nobody answers: one P1 escalation per blocked spell, which ends when it leaves
# blocked. No screen is read. Always on, overnight or not; a fleet-wide view, so tick --team skips it.
step_blocked_prompt() {
  if [ -z "$team" ]; then
    blocked_now="$("$registry" list --live | jq -c '[.[] | select(.tier != "Orchestrator" and .status == "Needs input"
      and (.status_detail // "") == "" and ([(.escalations // [])[]? | select(type == "object" and .resolved_at == null and (.parked // false) != true)] | length) == 0) | .name]')"
    for bn in $(jq -r --argjson p "$(jq -c '.blocked_prev // []' "$STATE_FILE")" --argjson t "$(jq -c '.blocked_told // []' "$STATE_FILE")" \
      '.[] | select(. as $n | ($p | index($n)) != null and ($t | index($n)) == null)' <<<"$blocked_now"); do
      "$registry" escalate "$bn" P1 "blocked on a permission prompt: look at its pane" >/dev/null 2>&1 || warn "could not escalate $bn, blocked on a prompt"
      st_upd --arg n "$bn" '$st + {blocked_told: ((($st.blocked_told // []) + [$n]) | unique)}'
    done
    st_upd --argjson b "$blocked_now" '$st + {blocked_prev: $b, blocked_told: [($st.blocked_told // [])[] | select(. as $n | $b | index($n))]}'
  fi
}
step blocked_prompt step_blocked_prompt

# --- escalations ------------------------------------------------------------------------------
step_escalations() {
  esc="$("$registry" escalations --open ${team:+--team "$team"})"
  add_events "$(jq -cn --slurpfile e <(printf '%s' "$esc") --slurpfile stf "$STATE_FILE" '$e[0] as $e
    | [$e[] | select(((.name + "|" + .id) as $k | ($stf[0].escalations_emitted // []) | index($k)) == null)
      | {type: "escalation", team, name, id, severity, message, options: (.options // []), at}]')"
  st_upd --slurpfile e <(printf '%s' "$esc") '$e[0] as $e
    | $st + {escalations_emitted: ((($st.escalations_emitted // []) + [$e[] | .name + "|" + .id]) | unique)}'

  # A parked escalation (the owner's, still open) is raised again every parked_remind_hours until someone resolves it.
  # Keyed name|id in parked_reminded with the epoch of the last reminder; the first reminder counts from parked_at.
  prem="$(parked_remind_hours)"
  add_events "$(jq -cn --slurpfile e <(printf '%s' "$esc") --slurpfile stf "$STATE_FILE" --argjson now "$now_epoch" --argjson h "$prem" '$e[0] as $e
    | [$e[] | select(.parked == true) | (.name + "|" + .id) as $k
      | ((($stf[0].parked_reminded // {})[$k]) // ((.parked_at // "") | if . == "" then $now else (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) end)) as $last
      | select($now - $last >= $h * 3600)
      | {type: "parked_reminder", team, name, id, severity, message, options: (.options // []), at}]')"
  allpk="$("$registry" escalations --open --parked)" # global: a --team tick must not drop another team's keys
  st_upd --slurpfile e <(printf '%s' "$allpk") --argjson seen "$(jq -c '[.[] | .name + "|" + .id]' <<<"$esc")" --argjson now "$now_epoch" --argjson h "$prem" '$e[0] as $e
    | $st + {parked_reminded: (($st.parked_reminded // {}) as $r | reduce ($e[] | select(.parked == true)) as $x ({};
        ($x.name + "|" + $x.id) as $k
        | ($r[$k] // (($x.parked_at // "") | if . == "" then $now else (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) end)) as $last
        | . + {($k): (if ($seen | index($k)) != null and $now - $last >= $h * 3600 then $now else $last end)}))}'
}
step escalations step_escalations

# --- PR discovery: a team's PR found by its head branch -----------------------------------------------------
# A builder pushes fleet/<slug>, whatever its worktree's branch is called (boot records fleet/<team>/<role>). Each
# worker's branch is read from its worktree (git branch --show-current, falling back to the row) and written back to
# the row. Then one read-only `gh pr list --state open` per repo of the teams with no PR on any row: an open PR whose
# head one of those teams pushed (common.sh head_team: a row's branch, fleet/<team>/..., fleet/<issue key>-...) is
# recorded on that team's worker whose branch it is, else its builder, the lead is told to start the tester, and
# pr_opened fires once per PR. Only same-repository PRs count (the list also returns fork PRs, and the repo is public).
step_pr_discovery() {
  if command -v "$FLEET_GH" >/dev/null 2>&1; then
    while IFS=$'\t' read -r bname rowbranch bwt; do
      [ -n "$bname" ] || continue
      bbranch=""; if [ -n "$bwt" ] && [ -d "$bwt" ]; then bbranch="$(git -C "$bwt" branch --show-current 2>/dev/null || true)"; fi
      case "$bbranch" in fleet/*) [ "$bbranch" = "$rowbranch" ] || "$registry" set "$bname" branch="$bbranch" >/dev/null || warn "could not write $bname's branch back" ;; esac
    done < <("$registry" list ${team:+--team "$team"} | jq -r '.[] | select(.tier == "Worker" and .status != "Retired" and .status != "Parked" and (.pr // "") == "")
      | [.name, (.branch // ""), (.worktree // "")] | @tsv')
    drows="$("$registry" list | jq -c '[.[] | select(type == "object" and .status != "Retired" and .tier != "Orchestrator")]')"
    # the teams to look for: not parked and a worker on a fleet/ branch (what boot gives a builder). A team that has a PR
    # is looked at too: a second PR for its issue is recorded next to the first (registry.sh add-pr).
    dteams="$(jq -c --arg only "$team" '[group_by(.team)[] | select(($only == "" or .[0].team == $only) and all(.[]; .status != "Parked")
      and any(.[]; .tier == "Worker" and ((.branch // "") | startswith("fleet/")))) | .[0].team]' <<<"$drows")"
    while IFS= read -r brepo; do
      [ -n "$brepo" ] || continue
      if [ ! -d "$brepo" ]; then warn "cannot look for PRs in '$brepo': not a directory"; continue; fi
      if ! found="$(cd "$brepo" && "$FLEET_GH" pr list --state open --limit 200 --json number,url,headRefName,state,isCrossRepository 2>/dev/null)"; then
        warn "gh could not list the open PRs in $brepo"; continue
      fi
      while IFS=$'\t' read -r bteam bname purl; do
        [ -n "$purl" ] || continue
        # already on a row of the team: nothing to record or announce
        [ "$("$registry" list --team "$bteam" | jq --arg u "$purl" 'any(.[]; (.pr // "") == $u or ((.prs // []) | index($u)) != null)')" = false ] || continue
        if [ "$("$registry" list --team "$bteam" | jq 'any(.[]; (.pr // "") != "")')" = true ]; then
          "$registry" add-pr "$bname" "$purl" >/dev/null || continue
        else
          "$registry" set "$bname" pr="$purl" >/dev/null || continue
        fi
        told=true
        "$FLEET_SCRIPTS/tell.sh" "$bteam/lead" "PR $purl is open; start the tester" >/dev/null 2>&1 || { told=false; warn "could not tell $bteam/lead about $purl"; }
        if [ "$(jq --arg u "$purl" '(.pr_opened_emitted // []) | index($u) == null' "$STATE_FILE")" = true ]; then
          add_events "$(jq -cn --arg t "$bteam" --arg n "$bname" --arg u "$purl" --argjson told "$told" '[{type: "pr_opened", team: $t, name: $n, url: $u, lead_told: $told}]')"
          st_upd --arg u "$purl" '$st + {pr_opened_emitted: ((($st.pr_opened_emitted // []) + [$u]) | unique)}'
        fi
      done < <(jq -r --slurpfile rows <(printf '%s' "$drows") --argjson teams "$dteams" --arg repo "$brepo" "$HEAD_TEAM_JQ"'$rows[0] as $rows
        | [.[]? | select(type == "object" and (.state // "OPEN") == "OPEN" and (.isCrossRepository // false) == false)
            | (.headRefName // "") as $h | ($h | head_team($rows)) as $t
            | select($t != null and ($teams | index($t)) != null and any($rows[]; .team == $t and (.repo // "") == $repo))
            | [$rows[] | select(.team == $t and .tier == "Worker")] as $w
            | [$t, (([$w[] | select((.branch // "") == $h)] + [$w[] | select(.name | endswith("/builder"))] + $w) | first | .name), .url]]
        | unique_by(.[2])[] | @tsv' <<<"$found" 2>/dev/null)
    done < <(jq -r --argjson teams "$dteams" '[.[] | select(.team as $t | $teams | index($t)) | .repo // empty | select(. != "")] | unique[]' <<<"$drows")
  fi
}
step pr_discovery step_pr_discovery

# --- pull requests ----------------------------------------------------------------------------
# A malformed row (pr, repo or signoff of the wrong type) is skipped with a warning; it never aborts the tick.
# Only a tester row of the PR's own team can sign a PR off.
step_pull_requests() {
  all_rows="$("$registry" list ${team:+--team "$team"})"
  badrows="$(printf '%s' "$all_rows" | jq -r '[.[] | select(type == "object") | select(((.pr // "") | type) != "string" or ((.repo // "") | type) != "string"
    or (.signoff != null and ((.signoff | type) != "object" or ((.signoff.sha // "") | type) != "string")) ) | (.name // "?" | tostring)] | join(", ")')"
  [ -z "$badrows" ] || warn "skipping malformed row(s) for PR checks: $badrows"
  # The one sign-off rule (5.0, Q17, common.sh pr_signoff): a tester of the team signed this PR, by name; the queue uses it too.
  prs="$(printf '%s' "$all_rows" | jq -c "$PR_DEFS"'
    . as $all
    | [.[] | select(type == "object" and .status == "Parked") | .team] as $parked
    | [.[] | select(type == "object" and .status != "Retired" and ((.comment_open // "") | tostring) != "") | .team] as $commented
    | [.[] | select(type == "object") | select(((.pr // "") | type) == "string" and ((.repo // "") | type) == "string"
        and (.signoff == null or ((.signoff | type) == "object" and ((.signoff.sha // "") | type) == "string")))
      | select(.status != "Retired")
      | . as $r | ([$r.pr // empty] + (if ($r.prs | type) == "array" then [$r.prs[] | strings] else [] end) | map(select(. != "")) | unique)[] as $u | $r + {pr: $u}]
    | group_by(.pr) | map(. as $g | {pr: .[0].pr, team: .[0].team, name: .[0].name, repo: (.[0].repo // ""),
        signoff: (pr_signoff($all; $g[0].team; $g[0].pr) // null), parked: (($parked | index($g[0].team)) != null),
        comment: (($commented | index($g[0].team)) != null)})')"
  read_now=(); ready_now=(); unknown_now=(); merged_now=(); conflicting=() # this tick's view of each PR, for the conflict rule below
  if [ "$(printf '%s' "$prs" | jq length)" != 0 ]; then
    if ! command -v "$FLEET_GH" >/dev/null 2>&1; then
      warn "$FLEET_GH not found; no PR events this tick"
    else
      no_ci="$(config_list no_pr_ci)"
      gh_offline=0; gh_skipped=0
      while IFS= read -r p; do
        [ "$gh_offline" = 0 ] || { gh_skipped=$((gh_skipped + 1)); continue; }
        url="$(printf '%s' "$p" | jq -r .pr)"
        if ! j="$(forge_pr_json "$url" 2>"$ghtmp")"; then
          # A network failure fails every other lookup the same way: one line for the tick, the rest are skipped.
          if grep -qiE 'error connecting to|could not resolve host|dial tcp|i/o timeout|network is unreachable' "$ghtmp"; then
            gh_offline=1; gh_skipped=1; continue
          fi
          warn "gh could not read $url: $(head -1 "$ghtmp")"; continue
        fi
        if ! printf '%s' "$j" | jq -e 'type == "object" and (.state | type == "string")' >/dev/null 2>&1; then
          warn "gh returned no PR state for $url"; continue
        fi
        # Ready is one rule (common.sh PR_DEFS), shared with the merge queue.
        ev="$(jq -cn --argjson p "$p" --slurpfile g <(printf '%s' "$j") --slurpfile stf "$STATE_FILE" --argjson noci "$no_ci" --argjson holds "$(holds_json)" "$PR_DEFS"'
          $g[0] | pr_noci_ok($noci; $p.repo; $p.pr) as $nociok | ((.headRefOid // "") | ascii_downcase) as $head
          | if .state == "MERGED" then
              (if (($stf[0].pr_merged_emitted // []) | index($p.pr)) == null then {type: "pr_merged", team: $p.team, name: $p.name, url: $p.pr} + (if $p.parked then {parked: true} else {} end) else null end)
            elif (pr_missing($p.signoff; $nociok; $p.comment) | length) == 0 and ($holds | has($p.pr) | not) and (($stf[0].pr_ready_emitted // []) | index($p.pr + "@" + $head)) == null
            then {type: "pr_ready", team: $p.team, name: $p.name, url: $p.pr, sha: $head, ci: pr_ci($nociok)}
            else null end')"
        # A PR that must merge after another (common.sh pr_after: "Merge after #N", "Depends on <url>", "Stacked on")
        # is not ready while that one is open: one read-only view per such PR, only for a PR about to be ready.
        if [ "$(printf '%s' "$ev" | jq -r '.type? // ""' 2>/dev/null)" = pr_ready ]; then
          while IFS= read -r tu; do
            [ -n "$tu" ] && [ "$tu" != "$url" ] || continue
            if [ "$(forge_pr_json "$tu" 2>/dev/null | jq -r '.state // ""' 2>/dev/null)" = OPEN ]; then ev=null; break; fi
          done < <(jq -r --arg u "$url" "$PR_DEFS"'pr_after($u)[]' <<<"$j" 2>/dev/null)
        fi
        # A team with another recorded PR still open is not merged: no pr_merged until every PR of the team has merged.
        if [ "$(printf '%s' "$ev" | jq -r '.type? // ""' 2>/dev/null)" = pr_merged ]; then
          while IFS= read -r tu; do
            [ -n "$tu" ] || continue
            if [ "$(forge_pr_json "$tu" 2>/dev/null | jq -r '.state // ""' 2>/dev/null)" = OPEN ]; then ev=null; break; fi
          done < <(printf '%s' "$prs" | jq -r --arg u "$url" --arg t "$(printf '%s' "$p" | jq -r .team)" '.[] | select(.team == $t and .pr != $u) | .pr')
        fi
        # \x1f, not a tab: a tab read collapses an empty field (a null mergeable), shifting the ones after it.
        IFS=$'\x1f' read -r pst pready pmerge phead pci pbehind < <(jq -rn --argjson p "$p" --slurpfile g <(printf '%s' "$j") --argjson noci "$no_ci" "$PR_DEFS"'
          $g[0] | [.state, ((pr_missing($p.signoff; pr_noci_ok($noci; $p.repo; $p.pr); $p.comment) | length) == 0), (.mergeable // ""), ((.headRefOid // "") | ascii_downcase),
            pr_ci(pr_noci_ok($noci; $p.repo; $p.pr)), (.mergeStateStatus == "BEHIND")]
          | map(tostring) | join("\u001f")')
        read_now+=("$url")
        # 5.0: CI ending on the PR head goes to the lead when it happens (once per PR, head and result).
        if [ "$pst" = OPEN ] && [ -n "$phead" ] && { [ "$pci" = green ] || [ "$pci" = red ]; }; then
          lead_event "$(printf '%s' "$p" | jq -r .team)" "ci|$url|$phead|$pci" "CI on $url at ${phead:0:7} is $pci."
        fi
        [ "$pready" != true ] || ready_now+=("$url")
        # GitHub still computing (mergeable unknown, e.g. right after a merge): a ready PR keeps its place in ready_prev.
        [ "$pst" != OPEN ] || [ "$pmerge" = MERGEABLE ] || [ "$pmerge" = CONFLICTING ] || unknown_now+=("$url")
        [ "$pst" != OPEN ] || [ "$pmerge" != CONFLICTING ] || conflicting+=("$url"$'\x1f'"$phead"$'\x1f'"$(printf '%s' "$p" | jq -r .team)"$'\x1f'"$(printf '%s' "$p" | jq -r .parked)"$'\x1f'"$(printf '%s' "$p" | jq -r '(.signoff // "") != ""')"$'\x1f'"conflict")
        # Behind its base (the repo requires up-to-date branches): the same path, with the detail "behind main".
        [ "$pst" != OPEN ] || [ "$pbehind" != true ] || [ "$pmerge" = CONFLICTING ] || conflicting+=("$url"$'\x1f'"$phead"$'\x1f'"$(printf '%s' "$p" | jq -r .team)"$'\x1f'"$(printf '%s' "$p" | jq -r .parked)"$'\x1f'"$(printf '%s' "$p" | jq -r '(.signoff // "") != ""')"$'\x1f'"behind")
        # Merged since the last tick (its pr_merged fires now), never a PR merged long ago that is still on a row.
        [ "$(printf '%s' "$ev" | jq -r '.type // ""' 2>/dev/null)" != pr_merged ] || merged_now+=("$url")
        # A head the tester has not signed while the builder is Done or Idle: the lead may have missed that the builder
        # finished. One nudge per (PR, head); never for a parked team.
        pteam="$(printf '%s' "$p" | jq -r .team)"
        bstat="$(printf '%s' "$all_rows" | jq -r --arg t "$pteam" '[.[] | select(type == "object" and .team == $t and ((.name // "") | endswith("/builder")) and .status != "Retired") | .status] | first // ""')"
        if [ "$pst" = OPEN ] && [ -n "$phead" ] && [ "$(printf '%s' "$p" | jq -r .parked)" != true ] && { [ "$bstat" = Done ] || [ "$bstat" = Idle ]; } &&
          printf '%s' "$p" | jq -e --arg h "$phead" '((.signoff // "") | ascii_downcase) as $s | $s == "" or ($h | startswith($s) | not)' >/dev/null &&
          [ "$(jq --arg k "$url@$phead" '(.head_nudged // []) | index($k) == null' "$STATE_FILE")" = true ]; then
          "$FLEET_SCRIPTS/tell.sh" "$pteam/lead" "PR $url head is now ${phead:0:7} and the builder is idle: read its report and start the tester" >/dev/null 2>&1 ||
            warn "could not tell $pteam/lead that $url has a head the tester has not signed"
          st_upd --arg k "$url@$phead" '$st + {head_nudged: ((($st.head_nudged // []) + [$k]) | unique)}'
        fi
        [ "$ev" != "null" ] || continue
        if [ "$(printf '%s' "$ev" | jq -r .type)" = pr_merged ]; then
          rteam="$(printf '%s' "$ev" | jq -r .team)"
          for fn in $("$registry" list --team "$rteam" | jq -r '.[] | select(.fixing == "true") | .name'); do "$registry" set "$fn" fixing= >/dev/null 2>&1 || true; done
          st_upd --arg u "$url" --argjson all "$(printf '%s' "$prs" | jq -c --arg t "$rteam" '[.[] | select(.team == $t) | .pr]')" \
            '$st + {pr_merged_emitted: ((($st.pr_merged_emitted // []) + [$u] + $all) | unique)}'
          # The loop retires the team at once: a merge needs no judgement, and a retire that waits for a model keeps a slot
          # taken. The event says whether it did, so the notice names the next step when it could not.
          if "$FLEET_SCRIPTS/retire.sh" "$rteam" --outcome Shipped >/dev/null 2>"$FLEET_STATE_DIR/retire.err"; then
            ev_log retired team="$rteam" detail="retired by the loop after its PR merged"
            ev="$(printf '%s' "$ev" | jq -c '. + {retired: true}')"
          else
            warn "could not retire $rteam after its merge: $(grep -v '^fleet: warning:' "$FLEET_STATE_DIR/retire.err" | sed -n 1p | sed 's/^fleet: //')"
            ev="$(printf '%s' "$ev" | jq -c '. + {retired: false}')"
          fi
          rm -f "$FLEET_STATE_DIR/retire.err"
        fi
        add_events "[$ev]"
        case "$(printf '%s' "$ev" | jq -r .type)" in
          pr_ready)
            lead_event "$(printf '%s' "$ev" | jq -r .team)" "ready|$(printf '%s' "$ev" | jq -r '.url + "|" + (.sha // "")')" \
              "$(printf '%s' "$ev" | jq -r .url) is ready: signed at its head, CI green, mergeable. The owner merges it; nothing more to do. Your team reads Ready and holds no slot."
            # What the PR leaves for the owner becomes linked issues (defer.sh files each once; quiet when there is none).
            "$FLEET_SCRIPTS/defer.sh" "$(printf '%s' "$ev" | jq -r .team)" --pr "$(printf '%s' "$ev" | jq -r .url)" >/dev/null 2>&1 || true
            # The PR is ready again: the team's fix is done, so it no longer goes over the slot limits.
            for fn in $("$registry" list --team "$(printf '%s' "$ev" | jq -r .team)" | jq -r '.[] | select(.fixing == "true") | .name'); do "$registry" set "$fn" fixing= >/dev/null 2>&1 || true; done
            st_upd --argjson e "$ev" '$st + {pr_ready_emitted: ((($st.pr_ready_emitted // []) + [$e.url + "@" + $e.sha]) | unique)}' ;;
        esac
      done < <(printf '%s' "$prs" | jq -c '.[]')
      [ "$gh_offline" = 0 ] || warn "gh offline: skipped $gh_skipped PR lookup(s) this tick"
    fi
  fi
  # A PR that was ready (in ready_prev: on the tick before, or since then while GitHub said mergeable unknown) or that
  # has a recorded sign-off, and conflicts now, leaves the merge queue. Its lead is told once per (PR, head) to bring it
  # up to date by merging the base into it (a merge commit, never a rewrite of history) and have the tester sign off
  # again. The cause is read from GitHub: the PRs merged into its base since the previous tick that changed files it also
  # changes (read-only), else the PRs merged this tick, else "main". A team that is Parked, or has an agent Done or
  # Zombie, is brought back first by catchup.sh (builder and tester in their worktrees, the lead briefed), at most twice
  # per PR; the third time a P1 escalation asks the user instead. When that is refused (a cap is full) nobody is told and
  # the notice says so. A team whose agents are live is only told. The queue's own rebuild does the rest.
  mlist=""; [ "${#merged_now[@]}" = 0 ] || mlist="$(printf '%s\n' "${merged_now[@]}" | paste -sd, - | sed 's/,/, /g')"
  since="$(jq -r '.last_tick_at // ""' "$STATE_FILE")"
  # Of the PRs behind their base, one per repo is told: the first in the merge queue's order (queue.json, as the last tick built it).
  qorder="$(jq -r '[(.queue.ready // [])[].url, (.queue.not_ready // [])[].url] | .[]' "$(queue_file)" 2>/dev/null || true)"
  behind_first=""
  for c in ${conflicting[@]+"${conflicting[@]}"}; do
    IFS=$'\x1f' read -r curl _ _ _ _ ckind <<<"$c"
    [ "$ckind" = behind ] || continue
    crank="$(printf '%s\n' "$qorder" | grep -nxF "$curl" | head -n 1 | cut -d: -f1 || true)"
    behind_first="$behind_first$(printf '%s' "$curl" | sed -E 's#^https?://[^/]+/([^/]+/[^/]+)/pull/.*#\1#') ${crank:-99999} $curl"$'\n'
  done
  behind_first="$(printf '%s' "$behind_first" | sort -k1,1 -k2,2n | awk '!seen[$1]++ {print $3}')"
  for c in ${conflicting[@]+"${conflicting[@]}"}; do
    IFS=$'\x1f' read -r curl chead cteam cparked csigned ckind <<<"$c"
    # one behind PR per repo at a time: the first in the queue's order; the rest wait until it has caught up
    [ "$ckind" != behind ] || printf '%s\n' "$behind_first" | grep -qxF "$curl" || continue
    jq -e --arg u "$curl" '(.ready_prev // []) | index($u) != null' "$STATE_FILE" >/dev/null || [ "$csigned" = true ] || continue
    [ "$(jq --arg k "$curl@$chead" '(.conflict_told // []) | index($k) == null' "$STATE_FILE")" = true ] || continue
    # the cause: PRs merged into its base since the last tick that share files with it
    cmerged="$mlist"
    if [ -n "$since" ] && command -v "$FLEET_GH" >/dev/null 2>&1; then
      cj="$("$FLEET_GH" pr view "$curl" --json baseRefName,files 2>/dev/null || true)"
      cbase="$(printf '%s' "$cj" | jq -r '.baseRefName // ""' 2>/dev/null || true)"
      crepo="$(printf '%s' "$curl" | sed -E 's#^https?://[^/]+/([^/]+/[^/]+)/pull/.*#\1#')"
      if [ -n "$cbase" ] && [ -n "$crepo" ]; then
        lj="$("$FLEET_GH" pr list --repo "$crepo" --state merged --base "$cbase" --limit 30 --json number,url,mergedAt,files 2>/dev/null || true)"
        cm="$(jq -rn --slurpfile m <(printf '%s' "${lj:-[]}") --slurpfile c <(printf '%s' "${cj:-{\}}") --arg since "$since" --arg u "$curl" '
          ([($c[0].files // [])[] | .path // empty]) as $mine
          | [($m[0] // [])[]? | select(.url != $u and (($since == "") or ((.mergedAt // "") >= $since))
              and ([(.files // [])[] | .path // empty] | any(. as $f | $mine | index($f) != null)))
            | .url] | join(", ")' 2>/dev/null || true)"
        [ -z "$cm" ] || cmerged="$cm"
      fi
    fi
    told=false; refused=""; cby="${cmerged:-}"
    cneed=false
    if [ "$cparked" = true ]; then cneed=true
    elif [ "$("$registry" list --team "$cteam" | jq '[.[] | select(.status != "Retired" and .tier != "Orchestrator") | .status] | any(. == "Done" or . == "Zombie" or . == "Parked")')" = true ]; then cneed=true; fi
    if $cneed; then
      ncatch="$(jq -r --arg k "$curl" '(.catchup_count // {})[$k] // 0' "$STATE_FILE")"
      if [ "$ncatch" -ge 2 ]; then
        refused="$curl was caught up $ncatch times and conflicts again"
        "$registry" escalate "$cteam/lead" P1 "$curl conflicts again after $ncatch catch-ups; merging the base into it did not hold. Look at it yourself or retire $cteam" \
          "look at it myself" "retire $cteam" >/dev/null 2>&1 || true
      elif "$FLEET_SCRIPTS/catchup.sh" "$cteam" "$curl" "$cby" >/dev/null 2>"$FLEET_STATE_DIR/catchup.err"; then
        told=true; st_upd --arg k "$curl" '$st + {catchup_count: (($st.catchup_count // {}) + {($k): ((($st.catchup_count // {})[$k] // 0) + 1)})}'
      else
        refused="$(grep -v '^fleet: warning:' "$FLEET_STATE_DIR/catchup.err" | head -n 1 | sed 's/^fleet: //')"; refused="${refused:-the catch-up failed}"
      fi
      rm -f "$FLEET_STATE_DIR/catchup.err"
    else
      if [ "$ckind" = behind ]; then cwhy="is behind main and cannot merge until it is up to date"; elif [ -n "$cby" ]; then cwhy="conflicts after $cby merged"; else cwhy="conflicts with main now"; fi
      "$FLEET_SCRIPTS/tell.sh" "$cteam/lead" "PR $curl $cwhy; bring it up to date: git fetch origin, git merge origin/main, run the repo's verify, a plain git push, and have the tester sign off again" >/dev/null 2>&1 && told=true
    fi
    add_events "$(jq -cn --arg t "$cteam" --arg u "$curl" --arg m "$cby" --argjson told "$told" --arg r "$refused" --arg k "$ckind" \
      '[{type: "pr_conflicting", team: $t, name: ($t + "/lead"), url: $u, detail: (if $k == "behind" then "behind main" elif $m != "" then "after " + $m else "with main" end), merged: $m,
         lead_told: $told} + (if $r != "" then {catchup_refused: $r} else {} end)]')"
    st_upd --arg k "$curl@$chead" '$st + {conflict_told: ((($st.conflict_told // []) + [$k]) | unique)}'
  done
  st_upd --arg at "${FLEET_NOW:-$(now)}" '$st + {last_tick_at: $at}'
  # The ready set of the PRs read now replaces theirs; a PR not read this tick (--team) keeps its entry, and so does a
  # ready one whose mergeable reads unknown now.
  st_upd --argjson read "$(printf '%s\n' ${read_now[@]+"${read_now[@]}"} | jq -Rsc 'split("\n") | map(select(. != ""))')" \
    --argjson ready "$(printf '%s\n' ${ready_now[@]+"${ready_now[@]}"} | jq -Rsc 'split("\n") | map(select(. != ""))')" \
    --argjson unknown "$(printf '%s\n' ${unknown_now[@]+"${unknown_now[@]}"} | jq -Rsc 'split("\n") | map(select(. != ""))')" \
    '($st.ready_prev // []) as $prev | $st + {ready_prev: (($prev - $read) + $ready + ($prev - ($prev - $unknown)) | unique)}'
}
step pull_requests step_pull_requests
step lead_events step_lead_events

# --- keep N teams running ------------------------------------------------------------------------------
# target_teams on the orchestrator row (registry.sh set orchestrator target_teams=N). One slot_free wake, once per change,
# only when a team could really start: fewer live teams than the target and than max_teams (counted as boot counts them:
# Parked teams do not); a configured repo (`repos` in config.toml) with fewer live teams than teams_per_repo; and at least
# one open issue nobody holds and nothing blocks (linear.sh candidates, read at most every 10 minutes; any candidate counts
# for any free repo, the Orchestrator picks; without a Linear key this third condition is skipped and the wake says so).
# Forgotten when a condition fails. The Orchestrator answers it by picking and booting (SKILL.md). A fleet-wide count, so
# tick --team skips it.
step_slot_free() {
  if [ -z "$team" ]; then
    tgt="$("$registry" get orchestrator 2>/dev/null | jq -r '.target_teams // empty' 2>/dev/null || true)"
    case "$tgt" in "" | *[!0-9]*) tgt="" ;; esac
    if [ -n "$tgt" ]; then
      read -r nlive cap sroom <<<"$(slot_room)"; sf_ok=false; sf_note=""; sf_key=""
      if [ "$nlive" -lt "$tgt" ] && [ "$sroom" = ok ]; then
        freerepos="$(jq -rn --argjson r "$(config_list repos)" --argjson per "$(teams_per_repo)" --argjson live "$("$registry" list --live | jq -c '[.[] | select(.tier != "Orchestrator") | {team, repo: (.repo // "")}] | unique')" '
          if ($r | length) == 0 then "any" else [$r[] | . as $x | select(([$live[] | select(.repo == $x or (.repo | split("/") | last) == ($x | split("/") | last)) | .team] | unique | length) < $per)] | join(",") end')"
        if [ -n "$freerepos" ]; then
          cand="-"; ckeyless=false
          if "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1; then
            cc="$(jq -c --argjson now "$now_epoch" '(.cand_cache // null) | select(. != null and ($now - .at) < 600)' "$STATE_FILE")"
            if [ -z "$cc" ]; then
              if cj="$("$FLEET_SCRIPTS/linear.sh" candidates 2>/dev/null)" && printf '%s' "$cj" | jq -e 'type == "array"' >/dev/null 2>&1; then
                cc="$(jq -cn --argjson at "$now_epoch" --argjson ids "$cj" '{at: $at, ids: $ids}')"; st_upd --argjson c "$cc" '$st + {cand_cache: $c}'
              fi
            fi
            if [ -n "$cc" ]; then
              held="$("$registry" list | jq -c '[.[] | select(.status != "Retired" and (.issue // "") != "") | .issue] | unique')"
              cand="$(jq -rn --argjson c "$cc" --argjson held "$held" '[$c.ids[] | select(. as $i | $held | index($i) | not)] | sort | join(",")')"
            else ckeyless=true; sf_note="; candidates could not be read"; fi
          else ckeyless=true; sf_note="; no Linear key, candidates not checked"; fi
          if $ckeyless || [ -n "$cand" ]; then
            sf_ok=true; sf_key="$nlive|$tgt|$freerepos|$(printf '%s' "$cand" | cksum | awk '{print $1}')"
          fi
        fi
      fi
      if $sf_ok; then
        sf_emit=false
        if $ckeyless; then
          # No candidate set to compare: a new count or repo set announces again (the key), as before.
          [ "$(jq -r '.slot_free_emitted // ""' "$STATE_FILE")" = "$sf_key" ] || sf_emit=true
        else
          # With a candidate set (the bootable work, held issues out) it announces once for it: again only for an
          # issue not in the announced set, or when more slots are free than at the announcement. A shrinking or unchanged
          # set is silent, and so is a team that starts and stops on the same candidates.
          sf_slots=$(( (tgt < cap ? tgt : cap) - nlive ))
          if [ "$(jq -r 'has("slot_free_set")' "$STATE_FILE")" != true ]; then sf_emit=true
          else
            [ "$(jq -rn --argjson s "$(jq -c '.slot_free_set' "$STATE_FILE")" --arg c "$cand" '[$c | split(",")[] | select(. != "") | . as $i | select($s | index($i) | not)] | length')" = 0 ] || sf_emit=true
            [ "$sf_slots" -le "$(jq -r '.slot_free_slots // 0' "$STATE_FILE")" ] || sf_emit=true
          fi
        fi
        if $sf_emit; then
          add_events "$(jq -cn --argjson n "$nlive" --argjson t "$tgt" --argjson fx "$("$registry" list --live | jq '[.[] | select(.fixing == "true") | .team] | unique | length')" --arg note "$sf_note" '[{type: "slot_free", team: "", name: "", live: $n, target: $t, fixing: $fx, detail: "\($n) live < target \($t)\($note)"}]')"
          if $ckeyless; then st_upd --arg k "$sf_key" '$st + {slot_free_emitted: $k}'
          else st_upd --arg c "$cand" --argjson sl "$sf_slots" '$st + {slot_free_set: ($c | split(",") | map(select(. != "")) | sort), slot_free_slots: $sl}'; fi
        fi
      else
        st_upd '$st | del(.slot_free_emitted, .slot_free_set, .slot_free_slots)'
      fi
    fi
  fi
}
step slot_free step_slot_free

# --- fleet run: when to stop ---------------------------------------------------------------------------------------
# While fleet run is active (run_active on the orchestrator row) the profile's `stop` ends it quietly: at an HH:MM time, or
# "no-work" once no team is live and no unblocked issue is left (the last candidates read). Ending it sets target_teams 0
# and clears run_active; running teams and their PRs carry on, and the morning report still comes.
step_run_stop() {
  if [ -z "$team" ] && [ "$("$registry" get orchestrator 2>/dev/null | jq -r '.run_active // ""' 2>/dev/null || true)" = true ]; then
    rstop="$(run_str stop never)"; rdo=false
    case "$rstop" in
      [0-2][0-9]:[0-5][0-9])
        # The next HH:MM after the run started: start 22:00 with stop 06:00 runs overnight and ends at 06:00 the next morning.
        rs_iso="$("$registry" get orchestrator 2>/dev/null | jq -r '.run_started // ""' 2>/dev/null || true)"
        if [ -n "$rs_iso" ]; then
          rs_epoch="$(jq -rn --arg t "$rs_iso" '$t | fromdateiso8601' 2>/dev/null || echo "$now_epoch")"
          rs_min=$((10#$(local_time "$rs_epoch" %H) * 60 + 10#$(local_time "$rs_epoch" %M))); st_min=$((10#${rstop%%:*} * 60 + 10#${rstop##*:}))
          rs_day=$((rs_epoch - rs_min * 60 - 10#$(local_time "$rs_epoch" %S))); [ "$st_min" -gt "$rs_min" ] || rs_day=$((rs_day + 86400))
          [ "$now_epoch" -lt $((rs_day + st_min * 60)) ] || rdo=true
        else
          [ $((10#$(local_time "$now_epoch" %H) * 60 + 10#$(local_time "$now_epoch" %M))) -lt $((10#${rstop%%:*} * 60 + 10#${rstop##*:})) ] || rdo=true
        fi ;;
      no-work)
        if [ "$(live_team_count)" = 0 ]; then
          rleft="$(jq -r --argjson held "$("$registry" list | jq -c '[.[] | select(.status != "Retired" and (.issue // "") != "") | .issue] | unique')" \
            '(.cand_cache // null) | if . == null then "?" else ([.ids[] | select(. as $i | $held | index($i) | not)] | length | tostring) end' "$STATE_FILE")"
          [ "$rleft" != 0 ] || rdo=true
        fi ;;
    esac
    if $rdo; then
      "$registry" set orchestrator target_teams=0 run_active= >/dev/null 2>&1 || warn "could not end fleet run"
      st_upd --argjson n "$now_epoch" '$st + {run_stopped_at: $n}'
    fi
  fi
}
step run_stop step_run_stop

# --- repos without a team ---------------------------------------------------------------------
# A parked team still covers its repo.
step_repos_without_team() {
  live="$("$registry" list | jq -c '[.[] | select(.tier != "Orchestrator" and (.status | IN("Done", "Retired") | not)) | .repo // ""]')"
  bare="$(jq -cn --argjson r "$(config_list repos)" --argjson live "$live" '
    [$r[] | . as $x | select(([$live[] | select(. == $x or (split("/") | last) == ($x | split("/") | last))] | length) == 0)]')"
  add_events "$(jq -cn --argjson b "$bare" --slurpfile stf "$STATE_FILE" '
    [$b[] | select((($stf[0].repo_idle_emitted // []) | index(.)) == null) | {type: "repo_without_team", team: "", name: ., repo: .}]')"
  st_upd --argjson b "$bare" '$st + {repo_idle_emitted: $b}'
}
step repos_without_team step_repos_without_team

# --- disk ---------------------------------------------------------------------------------------
step_disk() {
  if free="$(free_gb)"; then
    warn_at="$(warn_free_gb)"; was="$(jq -r '.disk // "ok"' "$STATE_FILE")"; now_d=ok
    [ "$free" -ge "$warn_at" ] || now_d=low
    if [ "$now_d" != "$was" ]; then
      add_events "$(jq -cn --arg t "$([ "$now_d" = low ] && echo disk || echo disk_ok)" --argjson f "$free" --argjson w "$warn_at" \
        '[{type: $t, team: "", name: "disk", free_gb: $f, warn_free_gb: $w}]')"
    fi
    st_upd --arg d "$now_d" '$st + {disk: $d}'
  fi
}
step disk step_disk

# --- prune: disk the fleet's tools fill ------------------------------------------------------------------------
# At most once an hour (prune_at), fleet-wide (not with --team). It measures what the fleet holds (its worktrees, the
# Go cache, what the docker prune can free) for the status disk line, and prunes when free disk is below warn_free_gb
# or a measured size passes prune_cap_gb (default 20): `go clean -cache` when the Go cache is over the cap or the disk
# is low; docker's dangling anonymous volumes (64-hex names only: a named volume is never touched, and never `docker
# volume prune`, whose meaning changed across Docker versions), its build cache (`builder prune -f`) and dangling
# images (`image prune -f`) when the build cache plus the dangling images pass the cap or the disk is low (unused
# tagged images and named volumes, which no step removes, never trigger it, or the build cache would go every hour).
# A missing tool skips its step with one warning. What the free disk gained is kept as the last reclaim.
step_prune() {
  if [ -z "$team" ] && [ $((now_epoch - $(jq -r '.prune_at // 0' "$STATE_FILE"))) -ge 3600 ]; then
    pcap="$(cfg_int prune_cap_gb 20)"; gobin="${FLEET_GO:-go}"; dk="${FLEET_DOCKER:-docker}"
    gocache=""; go_gb=0; dk_gb=0; have_dk=false; command -v "$dk" >/dev/null 2>&1 && have_dk=true
    if command -v "$gobin" >/dev/null 2>&1; then gocache="$("$gobin" env GOCACHE 2>/dev/null || true)"; go_gb="$(du_gb "$gocache")"; fi
    if $have_dk && ! dk_gb="$(docker_prunable_gb)"; then warn "$dk is installed but did not answer; its prune is skipped"; have_dk=false; dk_gb=0; fi
    held=$(($(du_gb "$FLEET_WORKTREES") + go_gb + dk_gb))
    f0="$(free_gb 2>/dev/null || true)"; low=false; [ -z "$f0" ] || [ "$f0" -ge "$(warn_free_gb)" ] || low=true
    pruned=false
    if $low || [ "$go_gb" -gt "$pcap" ]; then
      if [ -n "$gocache" ]; then "$gobin" clean -cache >/dev/null 2>&1 || warn "go clean -cache failed"; pruned=true
      else warn "go not found; the Go cache is not pruned"; fi
    fi
    if $low || [ "$dk_gb" -gt "$pcap" ]; then
      if $have_dk; then
        while IFS= read -r v; do
          anon_volume "$v" || continue
          "$dk" volume rm "$v" >/dev/null 2>&1 || warn "could not remove the dangling volume $v"
        done < <("$dk" volume ls -q --filter dangling=true 2>/dev/null || true)
        "$dk" builder prune -f >/dev/null 2>&1 || warn "docker builder prune failed"
        "$dk" image prune -f >/dev/null 2>&1 || warn "docker image prune failed"
        pruned=true
      else warn "docker not found; its volumes, build cache and images are not pruned"; fi
    fi
    rec="$(jq -r '.reclaimed_gb // 0' "$STATE_FILE")"
    if $pruned; then f1="$(free_gb 2>/dev/null || true)"; rec=0; [ -z "$f0" ] || [ -z "$f1" ] || [ "$f1" -le "$f0" ] || rec=$((f1 - f0)); fi
    [ "$held" -ge "$rec" ] || rec="$held"
    held_after="$held"; ! $pruned || held_after=$((held - rec))
    st_upd --argjson at "$now_epoch" --argjson h "$held_after" --argjson r "$rec" '$st + {prune_at: $at, held_gb: $h, reclaimed_gb: $r}'
  fi
}
step prune step_prune

# --- archive: weekly, and on every tick that finds fleet.json over the size cap ----------------------------------
# Past the cap (REGISTRY_CAP_KB, 512) `registry.sh archive` also moves the Retired rows with no lessons; when it did,
# one notice says how many (a reply line, not a wake).
step_archive() {
  week="$(date +%G-W%V)"; cap_kb="$(const_int REGISTRY_CAP_KB 512)"; reg_kb=$((($(wc -c <"$FLEET_REGISTRY" | tr -d ' ') + 1023) / 1024))
  if [ "$(jq -r '.archive_week // ""' "$STATE_FILE")" != "$week" ] || [ "$reg_kb" -gt "$cap_kb" ]; then
    if moved="$("$registry" archive 2>/dev/null)"; then
      if [ "$reg_kb" -gt "$cap_kb" ]; then
        n="$(jq --slurpfile m <(printf '%s' "$moved") '. as $a | [$m[0][] | $a.agents[.].lessons // "" | select(test("^Archived .* without a debrief \\(fleet.json over"))] | length' "$FLEET_ARCHIVE" 2>/dev/null || echo 0)"
        [ "${n:-0}" = 0 ] || notice_add "$(render_line archived n="$n" kb="$reg_kb" cap="$cap_kb")" '{"type": "archived"}'
      fi
    else warn "archive failed"; fi
    st_upd --arg w "$week" '$st + {archive_week: $w}'
  fi
}
step archive step_archive

# --- herdr's panel ---------------------------------------------------------------------------------------------
# A team whose state, PR or issue changed since the last tick shows it on herdr's panel again (common.sh herdr_meta);
# a team that did not change is not reported. meta_seen holds what each team showed last.
step_herdr_panel() {
  while IFS=$'\t' read -r mteam msig; do
    [ -n "$mteam" ] || continue
    [ "$(jq -r --arg t "$mteam" '(.meta_seen // {})[$t] // ""' "$STATE_FILE")" != "$msig" ] || continue
    herdr_meta "$mteam"
    st_upd --arg t "$mteam" --arg s "$msig" '$st + {meta_seen: (($st.meta_seen // {}) + {($t): $s})}'
  done < <("$registry" list ${team:+--team "$team"} | jq -r "$RENDER_DEFS"'[.[] | select(.status != "Retired" and .tier != "Orchestrator" and (.team // "") != "")]
    | group_by(.team)[] | [.[0].team, ((if any(.[]; .status == "Parked") then "Parked" else (map(.status | word) | sort_by(rank) | last) end)
      + "|" + ([.[].pr // empty] | first // "") + "|" + ([.[].issue // empty] | first // ""))] | @tsv')
}
step herdr_panel step_herdr_panel

# --- morning report ----------------------------------------------------------------------------------------
# The first tick on or after the report time each day writes the morning report (metrics.sh --morning) to
# reports/fleet-morning-<date>.md (common.sh report_dir: the Orchestrator's cwd) and wakes with its path, once per date.
# The time is `report_at` of the [run] profile (fleet run init, HH:MM local); without a profile, overnight mode's 07:00
# (the FLEET_MORNING_HOUR constant). With neither there is no report. The report covers the time since the last one (a day
# at most, an hour at least). After it is written, linear.sh verify-sweep applies the Verify expiry: an item the report just
# asked about is remembered as asked, one it announced is moved to Done with a comment.
step_morning_report() {
  if [ -z "$team" ] && [ -n "$(run_val report_at)" ]; then
    mday="$(local_time "$now_epoch" %Y-%m-%d)"; rat="$(run_str report_at "")"
    case "$rat" in [0-2][0-9]:[0-5][0-9]) rmin=$((10#${rat%%:*} * 60 + 10#${rat##*:})) ;; *) rmin=$(($(const_int MORNING_HOUR 7) * 60)) ;; esac
    nmin=$((10#$(local_time "$now_epoch" %H) * 60 + 10#$(local_time "$now_epoch" %M)))
    if [ "$nmin" -ge "$rmin" ] && [ "$(jq -r '.morning_date // ""' "$STATE_FILE")" != "$mday" ]; then
      mpath="$(report_dir)/fleet-morning-$mday.md"
      msince=$((now_epoch - $(jq -r '.morning_at // 0' "$STATE_FILE"))); [ "$msince" -le 86400 ] || msince=86400; [ "$msince" -ge 3600 ] || msince=3600
      if mkdir -p "$(dirname "$mpath")" && FLEET_NOW="$now_iso" "$FLEET_SCRIPTS/metrics.sh" --morning --since "$((msince / 60))m" >"$mpath" 2>/dev/null; then
        add_events "$(jq -cn --arg p "$mpath" --arg d "$mday" '[{type: "morning_report", team: "", name: "", path: $p, date: $d, detail: ("the morning report is " + $p)}]')"
        if "$FLEET_SCRIPTS/linear.sh" has-key >/dev/null 2>&1 && [ "$(linear_writes)" != off ]; then
          FLEET_NOW="$now_iso" "$FLEET_SCRIPTS/linear.sh" verify-sweep >/dev/null 2>&1 || warn "could not apply the Verify expiry"
        fi
      else warn "could not write the morning report to $mpath"; fi
      st_upd --arg d "$mday" --argjson n "$now_epoch" '$st + {morning_date: $d, morning_at: $n}'
    fi
  fi
}
step morning_report step_morning_report

# --- what changed for the owner: the merge queue, what needs the owner, what failed -----------------------------------------
# One status_changed wake goes out when the owner-facing signature changes: the merge queue (the ready PRs in their order,
# the not-ready ones and what each misses), the open escalations, the failed or dead rows and the usage backoff. A team
# starting, finishing or flipping Working/Idle/Stalled, or another machine's claim line, are not the owner's: the status
# table changing alone goes to the event log (state_flip) and wakes nobody. At most once every status_mins (the [run]
# profile, 10): changes in between wait for the next window. When the ready set changes (to a non-empty set) the same wake
# carries the push text "2 ready: merge #A, then #B", at most once every merge_push_mins (15). Nothing changed, nothing sent.
# The first look only records the signatures. A fleet-wide count, so tick --team skips it.
step_status_changed() {
  q_built=""; : >"$QUEUE_FILE"
  if [ -z "$team" ]; then
    q_built="$("$FLEET_SCRIPTS/queue.sh" 2>/dev/null)" || q_built=""
    printf '%s' "$q_built" >"$QUEUE_FILE"
    [ -z "$q_built" ] || {
      tfull="$(render_table --queue "$q_built" 2>/dev/null | cksum | awk '{print $1}')"
      tsig="$(jq -cn --argjson q "$q_built" --argjson esc "$("$registry" escalations --open | jq -c '[.[] | .name + "|" + .id]')" \
        --argjson bad "$("$registry" list | jq -c '[.[] | select(.status == "Failed" or .status == "Dead" or .status == "Zombie") | .name + "|" + .status]')" \
        --argjson usage "$(jq -c '(if (.usage_active // false) then (.usage_until // 0) else 0 end)' "$STATE_FILE")" \
        '{ready: [($q.ready // [])[] | .url], on_hold: [($q.on_hold // [])[] | .url], not_ready: [($q.not_ready // [])[] | [.url, (.missing // [])]], esc: ($esc | sort), bad: ($bad | sort), usage: $usage}' | cksum | awk '{print $1}')"
      rnow="$(jq -r '[(.ready // [])[] | .url] | join(" ")' <<<"$q_built")"
      rtxt="$(jq -r '(.ready // []) as $r | ($r | map(.url | capture("^https?://[^/]+/(?<o>[^/]+)/(?<r>[^/]+)/pull/(?<n>[0-9]+)")) | map(.r) | unique | length > 1) as $multi
        | if ($r | length) == 0 then "" else "\($r | length) ready: merge " + ([$r[] | .url | capture("^https?://[^/]+/[^/]+/(?<r>[^/]+)/pull/(?<n>[0-9]+)") | (if $multi then .r else "" end) + "#" + .n] | join(", then ")) end' <<<"$q_built")"
      if [ "$(jq -r 'has("owner_sig")' "$STATE_FILE")" != true ]; then
        st_upd --arg s "$tsig" --arg f "$tfull" --arg r "$rnow" --argjson n "$now_epoch" '$st + {owner_sig: $s, table_sig: $f, ready_sig: $r, status_sent_at: $n, ready_sent_at: $n}'
      else
        if [ "$tfull" != "$(jq -r '.table_sig // ""' "$STATE_FILE")" ]; then
          [ "$tsig" != "$(jq -r '.owner_sig' "$STATE_FILE")" ] || ev_log state_flip detail="the status table changed; nothing for the owner"
          st_upd --arg f "$tfull" '$st + {table_sig: $f}'
        fi
        s_due=false; r_due=false
        [ "$tsig" = "$(jq -r '.owner_sig' "$STATE_FILE")" ] || [ $((now_epoch - $(jq -r '.status_sent_at // 0' "$STATE_FILE"))) -lt $(($(run_int status_mins 10) * 60)) ] || s_due=true
        if [ "$rnow" != "$(jq -r '.ready_sig // ""' "$STATE_FILE")" ]; then
          if [ -z "$rnow" ]; then st_upd '$st + {ready_sig: ""}'
          elif [ $((now_epoch - $(jq -r '.ready_sent_at // 0' "$STATE_FILE"))) -ge $(($(run_int merge_push_mins 15) * 60)) ]; then r_due=true; fi
        fi
        if $s_due || $r_due; then
          add_events "$(jq -cn --arg r "$([ "$r_due" = true ] && printf '%s' "$rtxt")" '[{type: "status_changed", team: "", name: "", detail: "something changed for the owner"} + (if $r != "" then {ready: $r} else {} end)]')"
          st_upd --arg s "$tsig" --argjson n "$now_epoch" '$st + {owner_sig: $s, status_sent_at: $n}'
          ! $r_due || st_upd --arg r "$rnow" --argjson n "$now_epoch" '$st + {ready_sig: $r, ready_sent_at: $n}'
        fi
      fi
    }
  fi
}
step status_changed step_status_changed

# --- the event log ------------------------------------------------------------------------------------
step health step_health

step_event_log() {
  while IFS=$'\t' read -r etype eteam ename eurl esha eissue edetail; do
    [ -n "$etype" ] || continue
    [ "$eurl" != - ] || eurl=""; [ "$esha" != - ] || esha=""; [ "$eteam" != - ] || eteam=""; [ "$ename" != - ] || ename=""
    [ "$eissue" != - ] || eissue=""; [ "$edetail" != - ] || edetail=""
    ev_log "$etype" team="$eteam" name="$ename" pr="$eurl" sha="$esha" issue="$eissue" detail="$edetail"
  done < <(jq -r 'def d: if . == null or . == "" then "-" else tostring end;
    .[] | select(.type | IN("pr_opened", "pr_ready", "pr_merged", "pr_conflicting", "stalled", "dead", "failed", "needs_input", "stale_version", "slot_free", "usage_limit", "status_changed", "main_red", "signoff_failed",
      "claim_takeover", "claim_lost", "claim_released", "claim_held_pr", "claim_lapsed", "comment_pending", "morning_report", "tick_failing"))
    | [.type, (.team | d), (.name | d), (.url | d), (.sha | d), (if (.type | startswith("claim_")) or .type == "comment_pending" then (.issue | d) else "-" end),
       (if .type == "claim_lost" then "claimed by this machine, released by another"
        elif .type == "comment_pending" then (.state | d)
        elif (.type | startswith("claim_")) then ("holder " + (.holder // "?") + (if .detail then ": " + .detail elif .merged == true then ": PR merged" else "" end))
        elif (.type | IN("pr_conflicting", "morning_report", "tick_failing")) then (.detail | d) else "-" end)] | @tsv' "$EVENTS_FILE")
}
step event_log step_event_log

# --- notices: each wake's reply, rendered once for `fleet status` (references/output.md) --------------------------
step_notices() {
  while IFS= read -r ev; do
    [ -n "$ev" ] || continue
    txt="$(render_notice "$ev" 2>/dev/null)" || txt=""
    [ -z "$txt" ] || notice_add "$txt" "$ev"
  done < <(jq -c --arg wake "$WAKE_TYPES" ".[] | $WAKE_JQ" "$EVENTS_FILE")
}
step notices step_notices

# The state is rebuilt from what is live, so it cannot grow without bound: reported-once keys survive only while
# the thing they describe (a PR on a row, an open escalation, a claimed issue, a recent respawn) still exists.
step_state_rebuild() {
  live_prs="$("$registry" list | jq -c '[.[] | select(.status != "Retired") | (.pr // empty), (.prs // [])[]]')"
  live_esc="$("$registry" escalations --open | jq -c '[.[] | .name + "|" + .id]')"
  # The takeover and lost keys are checked against the rows claims_taken_over scans (Done and Parked included, a team
  # waiting on its merge keeps its claim), not --live: a Done row's key pruned each tick re-emitted the event every tick.
  claim_keys="$("$registry" list | jq -c '[.[] | select((.issue // "") != "" and .tier != "Orchestrator" and .status != "Retired") | .team + "|" + .issue]')"
  live_names="$("$registry" list --live | jq -c '[.[] | .name]')"
  row_names="$("$registry" list | jq -c '[.[] | select(.status != "Retired") | .name]')"
  live_teams="$("$registry" list --live | jq -c '[.[] | .team // empty] | unique')"
  held_issues="$("$registry" list | jq -c '[.[] | select(.status != "Retired") | .issue // empty | strings | select(. != "")] | unique')"
  retired_prs="$("$registry" list | jq -c '[.[] | select(.status == "Retired") | .pr // empty | strings | select(. != "")] | unique')"
  st_upd --argjson held "$held_issues" --argjson rprs "$retired_prs" --argjson holds "$(holds_json)" --argjson prs "$live_prs" --argjson esc "$live_esc" --argjson ck "$claim_keys" --argjson live_names "$live_names" --argjson row_names "$row_names" --argjson live_teams "$live_teams" --argjson now "$now_epoch" --argjson w "$(const_int RESPAWN_WINDOW_HOURS 6)" '
    def inrecent: map(select(. > $now - $w * 3600));
    $st
    + (if .pr_ready_emitted then {pr_ready_emitted: [.pr_ready_emitted[] | select(split("@")[0] as $u | ($prs | index($u)) and ($holds | has($u) | not))]} else {} end)
    + (if .head_nudged then {head_nudged: [.head_nudged[] | select(split("@")[0] as $u | $prs | index($u))]} else {} end)
    + (if .pr_merged_emitted then {pr_merged_emitted: [.pr_merged_emitted[] | select(. as $u | $prs | index($u))]} else {} end)
    + (if .pr_opened_emitted then {pr_opened_emitted: [.pr_opened_emitted[] | select(. as $u | $prs | index($u))]} else {} end)
    + (if .ready_prev then {ready_prev: [.ready_prev[] | select(. as $u | $prs | index($u))]} else {} end)
    + (if .conflict_told then {conflict_told: [.conflict_told[] | select(split("@")[0] as $u | $prs | index($u))]} else {} end)
    + (if .escalations_emitted then {escalations_emitted: [.escalations_emitted[] | select(. as $k | $esc | index($k))]} else {} end)
    + (if .takeover_emitted then {takeover_emitted: [.takeover_emitted[] | select(split("|")[0:2] | join("|") as $k | $ck | index($k))]} else {} end)
    + (if .comments_waiting then {comments_waiting: (.comments_waiting | with_entries(select(.key as $k | $held | index($k))))} else {} end)
    + (if .retired_pr_closed then {retired_pr_closed: [.retired_pr_closed[] | select(. as $u | $rprs | index($u))]} else {} end)
    + (if .lost_emitted then {lost_emitted: [.lost_emitted[] | select(. as $k | $ck | index($k))]} else {} end)
    + (if .stale_emitted then {stale_emitted: [.stale_emitted[] | select(split("|")[0] as $t | $live_teams | index($t))]} else {} end)
    + (if .lead_told then {lead_told: [.lead_told[] | select((split("|")[1]) as $x | ($row_names | index($x)) != null or ($prs | index($x)) != null)]} else {} end)
    + (if .brief_failed_emitted then {brief_failed_emitted: [.brief_failed_emitted[] | select(split("|")[0] as $n | $live_names | index($n))]} else {} end)
    + (if .respawns then {respawns: (.respawns | with_entries(.value |= inrecent) | with_entries(select(.value | length > 0)))} else {} end)'
}
step state_rebuild step_state_rebuild
tick_state_write "$(cat "$STATE_FILE")"
# The merge queue, built once here for every status until the next tick (common.sh fleet_queue).
q_built="$(cat "$QUEUE_FILE" 2>/dev/null || true)"
if [ -z "$team" ] && q="${q_built:-$("$FLEET_SCRIPTS/queue.sh" 2>/dev/null)}" && [ -n "$q" ]; then queue_write "$q"; fi
[ "$(jq length "$EVENTS_FILE")" = 0 ] || cat "$EVENTS_FILE"
