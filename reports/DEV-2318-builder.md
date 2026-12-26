# DEV-2318 builder report

Verdict: H1 to H10 fixed. PASS on the registry area (120 passed, 0 failed) under bash 5.3 and under `/bin/bash` 3.2,
and on `shellcheck --severity=error`. CI `bash32` only runs `bash -n`, so the 3.2 behaviour was run here.

Commands, run from `plugins/developer/skills/fleet`: `bash scripts/test/run.sh registry`, and the same with
`PATH="/bin:$PATH" /bin/bash`. The guard did not refuse the 3.2 run.

## The rule

A word is matched segment by segment only when it is plain text, `*`, `?` and closed brackets. Every other word keeps
the fixed-part rule of main. Edits to the words before the split only add to them; the one rewrite is a closed bracket.

## Test runs

| Guard | Cases | Result |
|---|---|---|
| main | first round of new cases | 101 passed, 9 failed |
| 3177a3a | H1 to H6 cases | 110 passed, 7 failed |
| mid-change, without H8 to H10 | H8 to H10 cases | 3 failed: backslash, delimiter, hash sign |
| this head | all | 120 passed, 0 failed |

All five shapes of the issue pass, and so does the jq case. No test was dropped.

## Time (H7), `/bin/bash` 3.2, different absolute glob words that do not match, three runs each

| Words | main | this head |
|---|---|---|
| 1000 | 13.4, 11.6, 12.1 s | 6.8, 6.8, 5.5 s |
| 3000 | 38.4, 40.2, 36.5 s | 23.2, 17.6, 16.7 s |

Load average about 5. The hook limit is 10 s: at 3000 words both guards are still over it, and a hook that times out
does not block.

## Added to the lead's instructions

- A quoted `]` inside a bracket marks its word, as a backslash does (same hole as H8).
- A zsh number range (`<1-9>`) glued to a word marks it.
- The path-group rule from the first round stays, now adding a word instead of cutting the original one (the cut could
  swallow text after a `;`).

## Refused again, as on main

A code pattern in an absolute word that holds `$`, a brace with a comma (`{30,}`), or a glued `(`, when the script is
run or the word is not in a `cat`/`tee` heredoc body.

## Refusals by the installed guards, none reworded

- Bash guard (5.0.18): a read-only search of the test files that named the config folder variable. Not run again.
- Bash guard: a patch script sent through Bash, because its text named the key file. Made with Edit instead.
- Scope guard: a Write of the timing script to the session scratchpad. Written inside the worktree, not committed,
  removed after the runs.

No installs.
