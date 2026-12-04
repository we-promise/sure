# R01 — Existing system analysis
Reviewed public upstream main, not the local fork: https://github.com/we-promise/sure and https://raw.githubusercontent.com/we-promise/sure/main/db/schema.rb (schema 8.1, version 2026_12_01_120000).

| Component | Evidence / required local verification |
|---|---|
| accounts | UUID id, family_id, owner_id, balance decimal(19,4), currency, accountable_type/id; balance is not proof of historical ownership |
| account_shares | account_id, user_id, permission, include_in_finances; sharing is not ownership |
| ExchangeRate | from_currency, to_currency, date, rate; exact-date lookup; positive finite rate validation |
| History / transactions | inspect local Balance, Entry, Transaction and transfer models; verify signs, opening balances, sync and imports |
| Authentication / authorization | inspect ApplicationController, Current and account policies; never assume family membership alone grants access |
| Jobs | inspect sync and import jobs; trigger future recalculation after commit |
| UI / tests | inspect routes, views, test and spec directories |

## Local verification (CMD)
`git rev-parse HEAD`, `git status`, `type db\schema.rb`, `tree app\models /f`, `tree app\controllers /f`, `tree app\jobs /f`, `tree test /f`.
Do not export credentials, logs or financial records. No account reader is shipped until authorization is verified. No migration is required for read-only FX reuse.
