# Expertise files

An agent forgets everything between sessions. An expertise file is what it remembers: a
short, curated file per role that the agent reads before it starts, and that gets better
after every team the role takes part in.

- **Location:** `<repo>/.claude/experts/<role>.md`, for example `.claude/experts/tester.md` or
  `.claude/experts/lead.md`. `boot.sh` points each agent at its file when one exists.

## Format

At most 50 lines, in this structure and no other. An expertise file that nobody can read in a minute stops being read.

```markdown
# <role> — expertise for <repo>

## Do
- <a concrete practice that worked, and why>

## Don't
- <a mistake that happened, what it cost, what to do instead>

## Know
- <a fact about this codebase the role keeps needing: a command, a path, a quirk>

## Changelog
- YYYY-MM-DD <team>: <one line on what changed>
```

The Changelog holds the last 3 lines; the oldest drops.

## Lessons and the daily PR

Retiring a team opens no PR. The Orchestrator records what the team learned as `lesson` notes on the team's lead row
(`registry.sh note [--archived] <team>/lead lesson "<role>: <one line>"`); nothing learned, nothing written. Once a day,
at the end of the morning report in the `fleet run` loop, the report's wake lists the repos with lessons newer than their last
expertise PR (`expertise.sh due`, with the watermark in `expertise.json` in the state dir). The Orchestrator rewrites each
affected file with everything since the last PR and opens one PR per repo (`expertise.sh open`). A repo with no new lessons
gets none, and none is opened while an earlier expertise PR is still open. The engineer merges them in the same sitting as
the report. Lessons of the role `fleet` go to the fleet plugin repo's `.claude/experts/lead.md`. The daily PR is the only
writer of expertise files, and the registry has no lessons field.

The PR rewrites the file; it never only appends. The rules (SKILL.md route H):

1. At most 50 lines. When full, a new lesson pushes out the weakest one.
2. A lesson stays only if it would change what an agent does. "The tests were slow" doesn't; "run `make test-unit`,
   not `make test`, while iterating: the full suite takes 9 minutes" does.
3. Duplicates and near-duplicates merge into one line.
4. Anything a test, linter or CI check now enforces is cut.
5. A lesson that contradicts the current code, specs or Decisions Log is cut.
6. The structure above stays fixed, so diffs stay readable.

`expertise.sh check` enforces the cap, the structure, the Changelog length, repeated lines and the append-only
refusal (a rewrite of a non-empty file that keeps every line and only adds). Rules 2 to 5 are the Orchestrator's judgement.
If the template itself caused the problem (a wrong role, a missing step, an exit criterion that can't be checked),
it proposes a template diff instead.
