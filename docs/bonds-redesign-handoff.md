# Bond redesign — handoff

Continuation instructions for picking up the bond modeling redesign. Read this
top to bottom before touching anything. The *design rationale* lives in
`docs/bonds-redesign.md` — this doc is the operational state + next steps.

## TL;DR

Bonds are being redesigned from a separate `Bond` account type into
`BondPosition` records that live inside any Investment account (so a user can
hold TIPS alongside ETFs in one IRA). The original PR (#4069, branch
`feat/bond-core`) is **postponed** pending this redesign; the maintainer
(@jjmata) agreed. Work continues on a fresh branch `feat/bond-positions` off
`origin/main`. **Steps 1–3 are done and verified** (engine re-parented, tax
wrapper + auto-buy reinvestment wired, bond values in the balance, tests green).
Steps 4–5 remain.

## ⚠️ Critical state warnings — read first

1. **Step 1 is committed** on `feat/bond-positions` (combobox fix and Step 1
   are separate commits). `db/schema.rb` was rebuilt from `main` + only the
   `bond_positions` table — the dev DB on 5431 is DRIFTED (it still has
   `bonds`, `bond_lots` and `holdings_snapshot_*` from `feat/bond-core`), so
   never commit a `schema.rb` dumped from it without diffing against `main`.
2. **Do NOT touch `feat/bond-core` or the git stashes.** `feat/bond-core` (last
   commit `a84fe3b0b`) holds the original PR and must stay intact.
   `stash@{0}` ("bond-core WIP: combobox fix, account.bond? refactor, demo
   data, design docs") holds the original branch's uncommitted work and is a
   safety net — leave it.
3. The branch also carries the unrelated **combobox CSS fix**
   (`app/assets/tailwind/application.css` +
   `test/system/combobox_dark_theme_test.rb`) in its own commit — keep it.

## Environment (this sandbox)

- Ruby 3.4.9 via mise. `mise activate` does NOT work in non-interactive shells;
  prepend PATH instead:
  `export PATH="$HOME/.local/share/mise/installs/ruby/3.4.9/bin:$PATH"`
- Postgres on **port 5431** (user/pass `postgres`/`postgres`). The dev DB is
  `sure_development`, test DB `sure_test`. Port 5432 is a different, unrelated
  Postgres — ignore it.
- Test env for all rails commands:
  `export DB_HOST=127.0.0.1 DB_PORT=5431 POSTGRES_USER=postgres POSTGRES_PASSWORD=postgres POSTGRES_DB=sure_test DISABLE_PARALLELIZATION=true`
- **`bin/rails test` (bare) FAILS** on a broken `tailwindcss-ruby` gem binary
  (`tailwindcss:build` prereq exits 1 silently — arch/libc issue in this
  sandbox). Two workarounds:
  - Run tests by passing file paths directly:
    `bin/rails test test/models/bond_position_test.rb` (direct args skip the
    prereq).
  - If you need the built CSS, the repo also has an npm Tailwind:
    `node_modules/.bin/tailwindcss -i app/assets/tailwind/application.css -o app/assets/builds/tailwind.css`.
- Schema format is `:ruby` → `db/schema.rb` is authoritative (regenerate via
  `db:migrate`).
- Selenium/system tests: there is no Selenium container running now (a
  `selenium/standalone-chromium` image is pulled on the host if needed; the old
  wiring used `SELENIUM_REMOTE_URL=http://localhost:4444` +
  `CAPYBARA_APP_HOST=192.168.1.18`). System tests are environment-flaky here
  (latency); prefer unit/controller tests.

## What Step 1 delivered (on `feat/bond-positions`, uncommitted)

Verified: `bin/rails test test/models/bond_position_test.rb test/jobs/settle_matured_bond_lots_job_test.rb`
→ 43 runs, 164 assertions, 0 failures. Broader regression (entry, account,
balance calculators) → 142 runs, 0 failures. rubocop clean.

**New files:**
- `db/migrate/20261008130000_create_bond_positions.rb` — `bond_positions`
  table: the full `bond_lots` shape (all columns, indexes, check constraints)
  with `bond_id` replaced by `account_id` (uuid FK), plus new nullable `cusip`
  and `isin` columns. entry FK is `on_delete: :restrict` with a unique partial
  index.
- `app/models/bond_position.rb` — the re-parented engine (adapted from the
  staged `bond_lot.rb`). `belongs_to :account`; the six `Bond::` constants
  (`SUBTYPES`, `RATE_TYPES`, `COUPON_FREQUENCIES`, `PRODUCT_DEFAULTS`,
  `INFLATION_LINKED_SUBTYPES`, `LEGACY_SUBTYPE_ALIASES`, plus `PRODUCT_LABELS`)
  relocated onto `BondPosition`; `BondPosition.long_subtype_label_for`; tax-exempt
  detection via `account.accountable.tax_treatment == "tax_exempt"`.
- `test/models/bond_position_test.rb` — re-parented test (builds positions on an
  Investment account in setup).

**Modified files:**
- `app/models/account.rb` — `has_many :bond_positions, dependent: :destroy`.
- `app/models/entry.rb` — `has_one :bond_position` + a `before_destroy` guard
  (`prevent_deletion_when_linked_bond_position_settled`) protecting a settled
  position's purchase/settlement entries from direct deletion, while allowing
  account/family cascade (via `destroyed_by_association`). Uses a LITERAL error
  string (no i18n key yet).
- `app/jobs/settle_matured_bond_lots_job.rb` + its test — re-pointed from Bond
  accounts to `BondPosition` across accounts.
- `db/schema.rb` — regenerated.

**Key fact that shaped the design:** `Investment` already has a `tax_treatment`
taxonomy via its `SUBTYPES` hash (`app/models/investment.rb`): `ira` →
`:tax_deferred`, `roth_ira` → `:tax_exempt`, `hsa` → `:tax_advantaged`, UK
`isa` → `:tax_exempt`, etc. So the account-level tax wrapper mostly already
exists — a user's IRA is `Investment.new(subtype: "ira")`. Bonds become
positions inside it.

## Starting-material files still on the branch (to resolve in later steps)

These were copied from `feat/bond-core` as reference/reuse and are staged but
NOT yet wired into the positions model. Rename/remove as their Step 4
equivalents are built; do not assume they are live:
- (`bond_lot.rb` / `bond_lot_test.rb` were deleted — they depended on the
  `Bond` model, which doesn't exist on this branch. Originals remain on
  `feat/bond-core`.)
- `app/views/bond_lots/_form.html.erb`, `app/javascript/controllers/bond_lot_form_controller.js`,
  `app/javascript/controllers/bond_lot_inflation_controller.js` — form reference
  material for Step 4 (bond purchase as an investment-account activity action).
- `config/locales/views/bonds/en.yml` — bond strings; the engine still
  references `bond_lots.activity.*` keys from here, so keep it until Step 4
  reworks the i18n.

## Next steps (from docs/bonds-redesign.md "Suggested implementation order")

Steps 1–3 done. Remaining: 4–5.

**Step 2 — DONE** (account-level tax wrapper + reinvestment)
- `ike` / `ikze` Investment subtypes (en + pl labels).
- `BondPosition#account_tax_sheltered?`: any non-taxable account withholds no
  settlement tax.
- `investments.auto_buy_new_bond_issues` (migration `20261026120000`) gates
  `should_auto_buy_new_issue?`; the auto-buy test is restored. The flag has no
  UI yet — expose it on the investment account form in Step 4.
- `schema.rb` was edited by hand (dev DB is drifted); test DB loaded via
  `db:schema:load`. The migration has not been run against the dev DB.

**Step 3 — DONE** (balance integration, no account-type branching)
- `Balance::SyncCache#get_holdings_value` = security holdings + Σ
  `estimated_current_value(on: date, allow_import: false)` of positions where
  `BondPosition#held_on?(date)` (purchase day up to, not including, `closed_on`).
- `Balance::BaseCalculator#flows_for_date` counts bond purchase/settlement
  transactions (`extra["bond_lot_id"]`) as non-cash flows too, like trades, so a
  purchase isn't misread as a market gain.
- `Balance::ForwardCalculator#calc_end_date` runs through today while any
  position is open (accrual continues without new entries).
- Open questions for Step 4:
  - **Linked (provider) accounts:** values fold in there too, via the reverse
    calculator — cash = provider total − (securities + bonds). If the provider
    already reports the bond as a security, it's double-counted. Probably
    offer "add bond" only on manual investment accounts.
  - **UI gap:** `account.balance` now includes bond value, but the holdings tab
    lists only securities until positions are surfaced there.

**Step 4 — controllers/routes/views + i18n**
- Bond purchase becomes an activity action available on any Investment account
  (alongside new-trade / new-transaction). Positions surface in the investment
  holdings tab (folds in the positions-tab work from `docs/bonds-followups.md`).
- Rename `bond_lots/`-named views/JS to `bond_position` naming; add the i18n
  key for the Entry guard's error message
  (`entries.destroy.blocked_settled_bond_position` or similar).
- Add the `cusip`/`isin` fields to the form.

**Step 5 — backfill migration** for any existing `Bond`-account data (expand/
contract: create → convert Bond accounts to Investment + re-parent lots → drop
`bond_lots` and the `Bond` accountable). See the "Migration shape" section in
`docs/bonds-redesign.md`. Only relevant if real `Bond`-account data exists in
production; verify on a migrations-built DB, not a drifted dev DB.

## Known scope/behavior notes (don't re-discover these)

- Settlement entry metadata keys are deliberately left as `bond_lot_id` /
  `bond_lot_settlement` (not renamed) — the balance layer keys on them, so a
  rename is a separate coordinated change, not a cleanup.
- The combobox CSS fix (`application.css`) is unrelated to bonds; the user
  explicitly chose NOT to split it into its own PR. Keep it on this branch.
- Two separate design questions the user raised, captured in
  `docs/bonds-redesign.md`: (a) CUSIP/ISIN tracking — now in the schema;
  (b) yield-based / mark-to-market valuation — NOT supported; the engine gives
  accrual-based BOOK value, not a brokerage-style current market price. Set
  expectations accordingly; true mark-to-market needs a per-bond price feed +
  a YTM discounting model (future work).

## Verification checklist for any change here

1. `export PATH=...ruby/3.4.9/bin:$PATH` and the test-DB env block above.
2. After a migration: apply to dev DB on 5431, regenerate `schema.rb`, then
   `db:test:prepare` (you may need `db:environment:set RAILS_ENV=test`).
3. Run affected tests by FILE PATH (not bare `bin/rails test`).
4. `bin/rubocop <changed files>` — repo expects zero offenses.
5. Commit incrementally — do not leave large uncommitted work.
