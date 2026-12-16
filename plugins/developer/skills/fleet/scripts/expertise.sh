#!/usr/bin/env bash
# The repo's expertise files, rewritten once a day from the lessons retired teams recorded (references/experts.md, SKILL.md route H).
#
#   expertise.sh check <current> <new>             exit 0 when <new> may replace <current>; else exit 1 and one reason line
#   expertise.sh due                               JSON: the repos with lessons newer than their watermark (expertise.json)
#   expertise.sh open <repo> <role>=<file>... --through <iso>   one PR against <repo>: each <file> becomes .claude/experts/<role>.md
#   expertise.sh mark <repo> <iso>                 move the repo's watermark (open does it once the PR exists)
#
# check refuses a file over the cap (EXPERTISE_CAP_LINES, 50), a file that is not one `# title` then `## Do`,
# `## Don't`, `## Know`, `## Changelog` in that order, a Changelog over 3 lines, a repeated line, and an append-only
# rewrite: <current> is not empty, <new> keeps every line of it and only adds. A rewrite cuts or merges something.
# open runs check on every file first (one refusal opens nothing), then commits on fleet/expertise-<date> from the
# default branch, pushes it, opens the PR with gh and moves the watermark to --through. While an earlier
# fleet/expertise-* PR is open it opens nothing and leaves the watermark. It never merges.
# Internal command: Check, list or open the daily expertise-file rewrite · e.g. expertise.sh check old.md new.md
set -euo pipefail
. "$(dirname "$0")/common.sh"

# Every line of the Do, Don't and Know sections, apart from the headings; the Changelog is left out.
expertise_body() { awk '/^## Changelog$/ { exit } /^#/ { next } NF' "$1"; }

expertise_check() {
  local cur="$1" new="$2" cap n heads body_n
  [ -f "$new" ] || { echo "no such file: $new"; return 1; }
  cap="$(const_int EXPERTISE_CAP_LINES 50)"
  n="$(wc -l <"$new" | tr -d ' ')"
  [ "$n" -le "$cap" ] || { echo "$n lines, over the $cap-line cap: cut the weakest lines"; return 1; }
  heads="$(grep -E '^#' "$new" | sed -E 's/^# .*/# title/' | paste -sd'|' -)"
  [ "$heads" = "# title|## Do|## Don't|## Know|## Changelog" ] || { echo "structure is not # title, ## Do, ## Don't, ## Know, ## Changelog"; return 1; }
  [ "$(awk '/^## Changelog$/ { on = 1; next } on && NF' "$new" | wc -l | tr -d ' ')" -le 3 ] || { echo "the Changelog holds at most 3 lines: drop the oldest"; return 1; }
  [ -z "$(expertise_body "$new" | sort | uniq -d)" ] || { echo "a line appears twice: merge it"; return 1; }
  if [ -s "$cur" ]; then
    body_n="$(expertise_body "$new" | wc -l | tr -d ' ')"
    if [ "$body_n" -gt "$(expertise_body "$cur" | wc -l | tr -d ' ')" ] &&
      [ -z "$(expertise_body "$cur" | grep -vxFf <(expertise_body "$new") || true)" ]; then
      echo "append-only: the file only grew; cut, merge or reword the weakest lines too"; return 1
    fi
  fi
}

# The repos with lessons newer than their watermark, as JSON: [{repo, through, lessons: [{role, text, team, at}]}].
# A lesson is a `lesson` note, "<role>: <one line>", on a team's lead row (live or archived). The role `fleet` is the
# fleet plugin's own: it goes to the repo in config.toml `repos` whose origin is ivorscott/cc-marketplace, and waits
# with one warning when there is none.
expertise_marks() { local f="$FLEET_STATE_DIR/expertise.json"; if [ -f "$f" ]; then cat "$f"; else echo '{}'; fi; }
expertise_due() {
  local plugin="" r rows
  for r in $(config_list repos | jq -r '.[]'); do
    [ "$(repo_slug "$r")" = ivorscott/cc-marketplace ] && { plugin="$r"; break; }
  done
  rows="$("$FLEET_SCRIPTS/registry.sh" list --with-archived)"
  [ -n "$plugin" ] || ! jq -e 'any(.[] | (.notes // [])[]; .kind == "lesson" and (.message | startswith("fleet: ")))' <<<"$rows" >/dev/null ||
    warn "no repo in config.toml repos has the origin ivorscott/cc-marketplace: lessons for the fleet wait"
  jq --arg plugin "$plugin" --argjson marks "$(expertise_marks)" '
    [.[] | select(.tier == "Lead") | . as $a | (.notes // [])[] | select(.kind == "lesson")
      | (.message | capture("^(?<role>[a-z0-9_-]+): (?<text>.+)$")?) as $l | select($l != null)
      | {repo: (if $l.role == "fleet" then $plugin else ($a.repo // "") end), role: $l.role, text: $l.text, team: $a.team, at: .at}
      | select(.repo != "" and .at > ($marks[.repo] // ""))]
    | group_by(.repo) | map({repo: .[0].repo, through: (map(.at) | max), lessons: map({role, text, team, at})})' <<<"$rows"
}

# expertise_mark <repo> <iso>: the repo's lessons up to <iso> are in a PR.
expertise_mark() {
  local f="$FLEET_STATE_DIR/expertise.json" tmp
  tmp="$(mktemp "$f.XXXXXX" 2>/dev/null || mktemp)"
  expertise_marks | jq --arg r "$1" --arg t "$2" '.[$r] = $t' >"$tmp" && mv "$tmp" "$f"
}

expertise_open() {
  local repo="$1" through="" def wt branch pair role f out files=()
  shift
  while [ $# -gt 0 ]; do
    case "$1" in --through) through="${2:?--through needs a time}"; shift 2 ;; *) files+=("$1"); shift ;; esac
  done
  [ -n "$through" ] && [ ${#files[@]} -gt 0 ] || die "usage: expertise.sh open <repo> <role>=<file>... --through <iso>"
  # An earlier expertise PR still open: no new one, and the lessons stay due for the next report.
  if [ -n "$(cd "$repo" && "$FLEET_GH" pr list --state open --json headRefName -q '.[] | select(.headRefName | startswith("fleet/expertise-")) | .headRefName' 2>/dev/null | head -1)" ]; then
    echo "skipped: an expertise PR is still open in $repo"; return 0
  fi
  def="$(default_branch "$repo")"; [ -n "$def" ] || die "cannot tell the default branch of $repo"
  git -C "$repo" fetch -q origin "$def" || die "cannot fetch origin in $repo"
  branch="fleet/expertise-$(date -u +%Y-%m-%d)"
  wt="$(mktemp -d)/wt"
  git -C "$repo" worktree add -q -b "$branch" "$wt" "origin/$def" || die "cannot open a worktree for $branch in $repo"
  for pair in "${files[@]}"; do
    role="${pair%%=*}"; f="${pair#*=}"
    out="$(expertise_check "$wt/.claude/experts/$role.md" "$f")" || { git -C "$repo" worktree remove --force "$wt"; git -C "$repo" branch -q -D "$branch"; die "$role: $out"; }
    mkdir -p "$wt/.claude/experts"; cp "$f" "$wt/.claude/experts/$role.md"
  done
  git -C "$wt" add .claude/experts
  git -C "$wt" commit -q -m "docs(experts): lessons through ${through%%T*}"
  git -C "$wt" push -q -u origin "$branch"
  (cd "$wt" && "$FLEET_GH" pr create --base "$def" --head "$branch" --title "docs(experts): lessons through ${through%%T*}" \
    --body "What the teams retired since the last expertise PR learned, rewritten into the expertise files under the 50-line cap: cut, merged and kept lines, not only added ones.")
  git -C "$repo" worktree remove --force "$wt"
  expertise_mark "$repo" "$through"
}

case "${1:-}" in
  check) [ $# = 3 ] || die "usage: expertise.sh check <current> <new>"; expertise_check "$2" "$3" ;;
  due) expertise_due ;;
  mark) [ $# = 3 ] || die "usage: expertise.sh mark <repo> <iso>"; expertise_mark "$2" "$3" ;;
  open) shift; [ $# -ge 3 ] || die "usage: expertise.sh open <repo> <role>=<file>... --through <iso>"; expertise_open "$@" ;;
  *) die "usage: expertise.sh check <current> <new> | due | mark <repo> <iso> | open <repo> <role>=<file>... --through <iso>" ;;
esac
