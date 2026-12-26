# DEV-2318 builder report

Verdict: PASS on the registry area (111 passed, 0 failed) and on `shellcheck --severity=error`. Full suite: CI.

Command, run from `plugins/developer/skills/fleet`: `bash scripts/test/run.sh registry`

## Before the change (new cases, old guard): 101 passed, 9 failed

```
FAIL bash guard: a CSS comment in a script passes (got 'deny', want 'allow')
FAIL bash guard: a JavaScript character class passes (got 'deny', want 'allow')
FAIL bash guard: a JavaScript pattern in a file written after cd passes (got 'deny', want 'allow')
FAIL bash guard: an awk program passes (got 'deny', want 'allow')
FAIL bash guard: a grep pattern passes, also beside -r (got 'deny', want 'allow')
FAIL bash guard: a jq regex passes (got 'deny', want 'allow')
FAIL bash guard: a shell heredoc behind cat on the same line is read (got 'allow', want 'deny')
FAIL bash guard: a substitution in an unquoted heredoc runs (got 'allow', want 'deny')
FAIL bash guard: the refusal names the refused word and the next step (got '1:0', want '1:1')
```

Added after this run: the braces and variables case, and the path-group half of the extended glob case.

## After: 111 passed, 0 failed

`shellcheck --severity=error` on the guard and `test/registry.sh`: exit 0. The warnings left on the guard were there before.

## Beyond the plan

- A group in an absolute path with a pattern behind it (zsh `/a/(b|c)/d*`) keeps the old refusal. Segment matching would
  have passed it.

## Left as before

- A lone regex such as `/[a-z]{3,}/` in a script that an interpreter runs is still refused: it can match any folder name.

## Refusals by the installed guard (5.0.18), none reworded

- A read-only search of the test files that named the config folder variable. Not run again; the change did not need it.
- A patch script sent through Bash, because its text named the key file. It should not have gone through Bash. The change
  was made with Edit instead, as the instructions ask.

No installs.
