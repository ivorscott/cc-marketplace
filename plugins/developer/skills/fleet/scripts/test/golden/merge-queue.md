Merge in this order:

| # | PR | Issue | Machine | After merge |
|---|---|---|---|---|
| 1 | https://github.com/acme/app-api/pull/12 | DEV-12 | test | — |
| 2 | https://github.com/acme/app-web/pull/5 | DEV-5 | test | — |
| 3 | https://github.com/acme/app-api/pull/10 | DEV-10 | test | renumber migration after #12 |
| 4 | https://github.com/acme/app-api/pull/11 | DEV-11 | test | rebase after #10 |

Not ready:
- https://github.com/acme/app-api/pull/13 ✗ no sign-off
