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

## The rewrite on retire

After every whole-team retire, whatever its outcome, the Orchestrator reads the team's rows (summaries, escalations,
discovered work, outcome) and the lead's last output, and decides what the team learned. Nothing: no PR. Otherwise it
rewrites each affected role's file and runs `expertise.sh open <team> <repo> <role>=<file>…`, which opens one PR per
repo. The engineer merges it like any other PR. There is no weekly PR and no lessons field in the registry.
Fleet behaviour (stalls, idle leads, handoffs) goes to the fleet plugin repo's own `.claude/experts/lead.md`.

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
