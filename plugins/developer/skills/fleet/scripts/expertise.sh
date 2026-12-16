#!/usr/bin/env bash
# The repo's expertise file, rewritten when a team retires (references/experts.md, SKILL.md route H).
#
#   expertise.sh check <current> <new>             exit 0 when <new> may replace <current>; else exit 1 and one reason line
#   expertise.sh open <team> <repo> <role>=<file>... one PR against <repo>: each <file> becomes .claude/experts/<role>.md
#
# check refuses a file over the cap (EXPERTISE_CAP_LINES, 50), a file that is not one `# title` then `## Do`,
# `## Don't`, `## Know`, `## Changelog` in that order, a Changelog over 3 lines, a repeated line, and an append-only
# rewrite: <current> is not empty, <new> keeps every line of it and only adds. A rewrite cuts or merges something.
# open runs check on every file first (one refusal opens nothing), then commits `docs(experts): <team> lessons` on
# fleet/expertise-<team> from the default branch, pushes it and opens the PR with gh. It never merges.
# Internal command: Check or open the expertise-file rewrite a retired team leaves · e.g. expertise.sh check old.md new.md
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

expertise_open() {
  local team="$1" repo="$2" def wt branch="fleet/expertise-$1" pair role f out
  shift 2
  [ $# -gt 0 ] || die "usage: expertise.sh open <team> <repo> <role>=<file>..."
  def="$(default_branch "$repo")"; [ -n "$def" ] || die "cannot tell the default branch of $repo"
  git -C "$repo" fetch -q origin "$def" || die "cannot fetch origin in $repo"
  wt="$(mktemp -d)/wt"
  git -C "$repo" worktree add -q -b "$branch" "$wt" "origin/$def" || die "cannot open a worktree for $branch in $repo"
  for pair in "$@"; do
    role="${pair%%=*}"; f="${pair#*=}"
    out="$(expertise_check "$wt/.claude/experts/$role.md" "$f")" || { git -C "$repo" worktree remove --force "$wt"; git -C "$repo" branch -q -D "$branch"; die "$role: $out"; }
    mkdir -p "$wt/.claude/experts"; cp "$f" "$wt/.claude/experts/$role.md"
  done
  git -C "$wt" add .claude/experts
  git -C "$wt" commit -q -m "docs(experts): $team lessons"
  git -C "$wt" push -q -u origin "$branch"
  (cd "$wt" && "$FLEET_GH" pr create --base "$def" --head "$branch" --title "docs(experts): $team lessons" \
    --body "What team $team learned, rewritten into the expertise files under the 50-line cap: cut, merged and kept lines, not only added ones.")
  git -C "$repo" worktree remove --force "$wt"
}

case "${1:-}" in
  check) [ $# = 3 ] || die "usage: expertise.sh check <current> <new>"; expertise_check "$2" "$3" ;;
  open) shift; [ $# -ge 3 ] || die "usage: expertise.sh open <team> <repo> <role>=<file>..."; expertise_open "$@" ;;
  *) die "usage: expertise.sh check <current> <new> | open <team> <repo> <role>=<file>..." ;;
esac
