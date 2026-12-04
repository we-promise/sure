# Phase 2 handoff: Zakat storage

Branch `zakat/phase-2`, pull request into `feature/zakat`. It builds on Phase 1, approved at
`46d97a67d`.

## Where the feature stands

| Phase | State | Main pieces |
| --- | --- | --- |
| 0 Rules doc | Done | `docs/zakat/RULES.md`: rules R1 to R12 with sources, edge cases, settings |
| 1 Engine | Approved | `app/models/zakat/*.rb`: pure Ruby, no database |
| 2 Storage | This PR | Four tables, `Zakat::AccountClassifier`, `Zakat::NisabLookup` |
| 3 Reading records | Next | Daily wealth series from `balances` |
| 4 Assessment | Later | `Family#zakat_assessment` joining 1, 2 and 3 |
| 5 UI, 6 Integration | Later | Page, "How we calculated" panel, demo data |

The plan is in the team's "Zakat in Sure build plan" PDF; the phase numbers above follow it.

## Phase 1 engine in brief

- `Zakat::Rules`: fixed figures and the three user choices.
  - `OPTIONS` lists them: `calendar` (lunar, solar), `hawl_method` (majority, hanafi), `nisab_metal`
    (gold, silver). `DEFAULT_OPTIONS` is lunar, majority, gold.
  - `resolve_options(hash)` validates and fills defaults; `basis_for(options)` names the school
    behind each choice.
  - `rule_id(key)` maps a rule key such as `:debts` to its RULES.md ID (`R10`).
- `Zakat::HawlTracker.new(wealth_by_date:, price_by_date:, method:, calendar:, nisab_metal:)`
  follows the hawl day by day.
  - Each day's nisab uses that day's price. A missing price, or one of zero or below, stops
    tracking: see `withheld?`, `withheld_on` and `withheld_reason`.
  - `hawls` keeps every hawl, broken ones included (`stopped_on`). `hawl_on(date)` returns the hawl
    in force on a past date.
  - Solar anniversaries are counted from the first hawl's start, so 29 February stays put.
- `Zakat::Calculator.new(lines:, price_per_gram:, hawl:, as_of:, currency:, **options)` gives
  `status`, `due`, `amount_if_due` and `steps`, the explanation. `options` reports the choices
  used. Every amount must already be in `currency`.
- Per-user settings live in `users.preferences`:
  - `zakat_enabled` is off by default; `User#zakat_enabled?` reads it.
  - `zakat_calendar`, `zakat_hawl_method` and `zakat_nisab_metal` are read through
    `User#zakat_options`.
  - The page is Settings → Preferences (`Settings::PreferencesController`).

## What Phase 2 added

| Table / class | Purpose | Notes |
| --- | --- | --- |
| `zakat_profiles` / `ZakatProfile` | One per family: `anniversary_date`, `jewelry_rule` (exempt, zakatable), `debt_rule` (twelve_months, full, none) | `Family has_one :zakat_profile`. String columns plus DB check constraints, not Rails enums: `none` would clash with `ActiveRecord::Relation#none`. |
| `zakat_account_settings` / `ZakatAccountSetting` | One per account: `treatment`, `zakatable_percent` (0 to 100), `note` | `Account has_one :zakat_account_setting`. Debt treatments are only allowed on liabilities, asset treatments only on assets. |
| `Zakat::AccountClassifier` | `new(profile:).classify(account)` returns a `Result` with treatment, kind (`:asset`, `:debt` or `:exempt`), percent, rule_key, source (`:auto` or `:user`) and needs_review | Defaults follow the "How Sure accounts map to rules" table in RULES.md. `jewelry` follows `profile.jewelry_rule`. |
| `zakat_metal_prices` / `ZakatMetalPrice` | Dated gold or silver price per gram, by currency; `source` is manual or provider | Unique per family, date, metal and currency. Price must be above 0, checked by both the model and the database. |
| `Zakat::NisabLookup` | `new(family, metal:)` | `price_on(date)` and `on(date)` use the latest price on or before the date, in the family currency. They return nil when there is none or it can't be converted. `price_series(from:, to:)` feeds `HawlTracker`. |
| `zakat_payments` / `ZakatPayment` | Zakat paid, with `hawl_due_date` | `for_hawl(date)` and `total_in(currency)`, which converts at each payment's date. Paid Zakat is never subtracted from wealth (R12). |

Decision: the year, hawl method and nisab metal stay **per user** (Phase 1, approved). The profile
holds only family-wide inputs.

## Gotchas

- **Migrations are not run.** `db/migrate/20261204100000`–`100300` exist and `db/schema.rb` was
  edited by hand to match, so the test database is right. The dev database needs
  `bin/rails db:migrate`, run by the user.
- **Tests run in Docker:**
  `docker exec -w /workspace sure-main_devcontainer-app-1 bash -lc 'bin/rails test ...'`.
  Host Ruby can't run the app.
  - The full suite takes about 5 minutes with `PARALLEL_WORKERS=4`.
  - Browser tests use the `selenium` container: `bin/rails test test/system/zakat_settings_test.rb`.
- **Don't run `i18n-tasks normalize` across the repo.** It rewraps every English locale file.
  Sort only the file you changed, and keep its long lines unwrapped.
- **Money comparisons across currencies raise in tests** (`strict_currency`). Convert first with
  `exchange_to(currency, date:)`.
- **Fixtures:** `zakat_profiles(:dylan_family)`; `zakat_metal_prices(:gold_january)` at $100/g on
  2026-01-01; `(:gold_february)` at $110 on 2026-02-01; `(:silver_january)` at $1.20;
  `zakat_account_settings(:gold_coins)` on `accounts(:other_asset)`; and
  `zakat_payments(:march_2026)`.

## Tests added

- `test/models/zakat_profile_test.rb`
- `test/models/zakat_account_setting_test.rb`
- `test/models/zakat_metal_price_test.rb`
- `test/models/zakat_payment_test.rb`
- `test/models/zakat/account_classifier_test.rb`: one test per mapping row.
- `test/models/zakat/nisab_lookup_test.rb`
- `test/system/zakat_settings_test.rb`: the choices save and reload in a real browser. The Phase 1
  reviewer asked for this check.

## Next: Phase 3

Build `Zakat::WealthSeries` (`app/models/zakat/wealth_series.rb`). For a family and a date range:

- Read `balances` for active, enabled accounts.
- Classify each account with `Zakat::AccountClassifier`, apply its percent, and convert each day
  at that day's rate.
- Carry forward days without a balance row.
- Return `{ date => { lines:, net: } }`.
- Investments split `end_cash_balance` (always 100%) from `end_non_cash_balance` (the account's
  percent).
- Debts follow `profile.debt_rule`. Under `twelve_months`, a `Loan` counts
  `min(balance, 12 × Loan#monthly_payment)`, or the full balance with a warning when no payment
  is known.
