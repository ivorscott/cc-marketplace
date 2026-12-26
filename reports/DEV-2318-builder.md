# DEV-2318 builder report

Verdict: narrowed rule in ae235e5, ready for the tester's one last check.

- PASS: registry area, 110 passed, 0 failed, under bash 5 and under the system bash (ae235e5's tree).
- PASS: four issue shapes (character class, JavaScript pattern, awk program, grep pattern).
- PASS (refused, as decided): the CSS comment and the jq pattern.
- PASS: N1 to N4, H1 to H6, H8 to H10 shapes are refused. H7 was run time: UNVERIFIED, not measured again.
- UNVERIFIED: shellcheck on the final edit; CI runs it.

Rule: main's glob loop, plus one skip for an absolute word of plain names whose first one matches no root folder and
not the key's. Added by me: a word glued to `(` or a zsh number range, and a command with a backslash-newline, follow
main. Stricter than main: a heredoc body is read when `;` or `&` sits between `cat`/`tee` and `<<`.

Refused by the installed guard (5.0.18): one command holding the heredoc edit, a comment patch and the test runs.
With the lead's approval the edits were made with Edit and the tests run as plain commands. No installs.
