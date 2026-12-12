# Working with bond positions

Reference for changes to bond positions. Covers the data model, how
positions feed balances, settlement and tax, the surfaces that show them,
and the gotchas worth knowing before you touch the code.

## Architecture overview

```text
BondPositionsController#new / #create (turbo-frame: modal)
  → account.bond_positions.new(params) → before_validation presets/defaults
  → save_with_purchase_entry!  (position + purchase Transaction, extra: bond_lot_id)
  → after_commit settle_if_already_matured!  (back-dated, already matured)

HoldingsController#index
  → @bond_positions = account.bond_positions.open  → bond_positions/_holding_row

BondPositionsController#show (drawer)
  → estimated_current_value, total/projected return, capitalization_history

Balance::ForwardCalculator
  → Balance::SyncCache#bond_positions_value(date)  (added to holdings value)
  → BaseCalculator#bond_position_entry?  (purchase/settlement are non-cash flows)

SettleMaturedBondLotsJob (cron, daily)
  → BondPosition.open.where(auto_close_on_maturity: true, maturity_date <= today)
  → settle_if_matured!  → settlement Transaction (extra: bond_lot_id + bond_lot_settlement)
                        → optional reinvestment position (auto-buy)
```

## Key files

Model layer:

- `app/models/bond_position.rb` — taxonomy, presets, validations, accrual
  engine (`estimated_current_value`, `capitalization_history`), settlement,
  tax and reinvestment.
- `app/models/account.rb` — `has_many :bond_positions`,
  `#supports_bond_positions?`, `#offers_bond_auto_buy?`.
- `app/models/investment.rb` — `ike` / `ikze` subtypes;
  `investments.auto_buy_new_bond_issues` column.
- `app/models/entry.rb` — `has_one :bond_position`; the
  settled-position delete guard.
- `app/models/transaction.rb` — `#bond_position_movement?` (category locked).
- `app/models/balance/sync_cache.rb`, `base_calculator.rb`,
  `forward_calculator.rb` — balance integration.
- `app/jobs/settle_matured_bond_lots_job.rb` — scheduled in
  `config/schedule.yml`.

Controllers / routes:

- `app/controllers/bond_positions_controller.rb` — new / create / show /
  edit / update / destroy, scoped to `Current.family` accounts the user can
  access and that `supports_bond_positions?`.
- `app/controllers/holdings_controller.rb` — loads open positions for the
  holdings tab.
- `app/controllers/investments_controller.rb` — permits
  `auto_buy_new_bond_issues`.
- `app/controllers/transactions/bulk_deletions_controller.rb` — skips
  guarded entries instead of aborting the batch.

Views and Stimulus:

- `app/views/bond_positions/` — `_form`, `new`, `edit`, `show` (drawer with
  interest-by-period history), `_holding_row`.
- `app/views/holdings/index.html.erb` — bond rows next to security holdings.
- `app/views/investments/_form.html.erb` — auto-buy toggle.
- `app/views/transactions/_transaction.html.erb`,
  `_transaction_category.html.erb` — bond icon, subtitle and read-only Bond
  pill instead of a category.
- `app/components/UI/account/activity_feed.html.erb` — "New bond" action.
- `app/javascript/controllers/bond_position_form_controller.js` — product
  presets fill and lock term and CPI lag.
- `app/javascript/controllers/bond_position_inflation_controller.js` —
  shows the inflation-linked fields.
- `config/locales/views/bond_positions/{en,pl}.yml`.

Tests:

- `test/models/bond_position_test.rb`, `test/jobs/settle_matured_bond_lots_job_test.rb`,
  `test/models/balance/forward_calculator_test.rb`,
  `test/controllers/bond_positions_controller_test.rb`,
  `test/system/bond_positions_test.rb`.

## Data model

A bond position `belongs_to :account` (an investment account) and carries its
own lifecycle: `purchased_on`, `amount`, `term_months`, `maturity_date`,
`issue_date`, `units`, `nominal_per_unit`, `rate_type`, `coupon_frequency`,
`interest_rate`, the inflation-linked fields (`first_period_rate`,
`inflation_margin`, `inflation_rate_assumption`, `cpi_lag_months`),
`early_redemption_fee`, tax fields (`tax_strategy`, `tax_rate`), settlement
fields (`closed_on`, `settlement_amount`, `tax_withheld`) and `entry_id`, the
purchase entry.

Positions do not reuse `Holding`. Holdings are keyed to a `Security`, valued
at market price and materialized from `Trade` entries. A position has no
security or price and values itself from its own rate and maturity; putting
bond fields on `holdings` would make most of its columns nullable and push
bond checks into the holdings materializer.

Taxonomy lives on `BondPosition`: `SUBTYPES`, `RATE_TYPES`,
`COUPON_FREQUENCIES`, `TAX_STRATEGIES`, and the product presets
`PRODUCT_DEFAULTS` / `PRODUCT_LABELS` (e.g. `us_t_bill_52w`, `us_tips_10y`,
`pl_eod`). A preset only pre-fills a position through `before_validation`
callbacks; each position stores its own values afterwards. Labels come from
`bond_positions.products` and `bond_positions.subtypes` in the locale files.
Week-based bills also set `term_days` (28 or 364 days). It sets the maturity
date only while the position's `term_months` still equals the preset's; a
position given another term matures by months instead.

`cusip` and `isin` are optional and not unique: the same bond can be held as
several positions. `product_code` is a preset key, not an identifier.

## Valuation

`estimated_current_value` is **accrued book value**: principal plus interest
at the position's own rate, day-counted to the valuation date. It only rises
towards redemption and never reflects a market markdown. The UI labels it as
book value, not a quote.

- Principal is the amount paid. Only inflation-linked positions use
  `units * nominal_per_unit` instead; the form shows units only for them.
  A bill's discount to face value is not modelled: its rate accrues on the
  price paid.
- `at_maturity` coupons compound (reinvested). Periodic coupons accrue as
  simple interest and stay in the position's value until settlement; no
  coupon cash entry is booked on the coupon date.
- Inflation-linked positions earn `first_period_rate` for the first rate
  period, then inflation plus `inflation_margin` per period. Inflation comes
  from the manual `inflation_rate_assumption`; no index series is imported.
  The 0% rate floor (`deflation_floor_applies?`) applies to `pl_` products
  only. This matches Polish retail treasury bonds; US TIPS and I bonds are
  approximations.
- `capitalization_history` returns one row per accrual period, with
  `partial_period` set only when today, maturity or a late issue date cuts
  the period short, and `capitalized` for full periods of reinvesting bonds.

## Balance integration

There is no `account.bond?` branching anywhere:

- `Balance::SyncCache` adds the value of positions held on each date to that
  day's holdings value.
- Transactions whose `extra` carries `bond_lot_id` (the position id, on both
  purchase and settlement; settlement also sets `bond_lot_settlement`) are
  non-cash flows, like trades: a purchase moves value from cash into holdings,
  and settlement moves it back. The key name predates the `BondPosition`
  model and is kept for existing entries.
- The forward calculator runs through today while any position is open, so
  accrual shows up on days without entries.

The `extra` keys are the contract between the position and the balance
layer. Keep them when changing how entries are created.

## Settlement, tax and auto-buy

`settle_if_matured!` books one settlement transaction for the net proceeds
and records `closed_on`, `settlement_amount` and `tax_withheld`. It runs from
`SettleMaturedBondLotsJob` (daily) for positions with
`auto_close_on_maturity`, and from `after_commit` when a position is saved
already past maturity.

Tax comes from the account's wrapper, not the bond
(`account_tax_sheltered?`):

- Any non-taxable wrapper (`tax_exempt`, `tax_deferred`, `tax_advantaged`,
  e.g. Roth IRA, IRA, ISA, IKE, IKZE, HSA) makes `effective_tax_strategy`
  `exempt` at settlement. The position keeps its own `tax_strategy` and
  `tax_rate` for if the account becomes taxable, and the settlement entry
  records the strategy actually applied.
- A taxable account withholds `tax_rate` percent of the gain. It defaults to
  19% (`PL_WITHHOLDING_TAX_RATE_PERCENT`) for `pl_` products and 0% for
  everything else; users can override it per position. When the product
  changes, a rate still at the old product's default moves to the new one's;
  an override that differs is kept.

When the account has `auto_buy_new_bond_issues` on, a matured
inflation-linked position rolls into a new issue if the proceeds cover at
least one unit. The new position is flagged `requires_rate_review` until its
rates are filled in; `BondPosition.needs_rate_review` finds them. The toggle
is offered only where `Account#offers_bond_auto_buy?`.

## Where positions can be added

Only on **manual** investment accounts (`Account#supports_bond_positions?`).
A linked brokerage already reports the bonds it holds as securities, so a
manual position there would be counted twice. For the same reason
`AccountProvider` refuses to link an account that holds open positions.

Open positions purchased by today show in the holdings tab. Settled ones are
reachable from their settlement entry: the transaction drawer of a bond entry
has a "View bond" link.

## Gotchas

Bond entries change only through their position. `Entry` rejects updates to
the date, amount, currency, account, `excluded` or transaction kind of an entry
whose `extra` has `bond_lot_id`, unless `bond_position_write` is set (only
`BondPosition#update_purchase_entry!` sets it). The transaction drawer locks
those fields and replaces its settings with a "View bond" link, bulk edits skip
the date, convert-to-trade refuses them, and transfer auto-matching ignores
them.

`Entry` also refuses to delete a purchase or settlement entry of a settled
position unless it is destroyed through its account
(`destroyed_by_association`). Bulk deletion counts those as skipped rather than
failing the batch.

An account's currency can't change while it holds bond positions, because a
position's amounts have no currency of their own.

Family export writes `BondPosition` rows with their purchase and settlement
transaction ids and the bond keys of those transactions' `extra`, which the
transaction rows leave out. `Family::DataImporter#import_bond_positions` writes
them back as exported (no model callbacks) and re-points `bond_lot_id` at the
new ids. A retried session chunk leaves a position that has settled since
untouched, and a position whose purchase is in another currency than its
account is skipped. The account's `auto_buy_new_bond_issues` is restored
with it. Reverting an import removes its bond positions before its entries.

Purchase and settlement entries can't be categorized
(`Transaction#category_editable?` returns false for bond movements), so they
never show up in income or spending.

`Balance::SyncCache` values every held position on every day of the sync
window, and each valuation walks periods from `purchased_on`. Long-dated
positions with a full-history sync cost O(days × periods); compute a forward
series in one pass if that shows up in sync timings.

## Demo data

`Demo::Generator#generate_bond_positions!` adds four positions through
`save_with_purchase_entry!`, each funded by a transfer from checking:

- Schwab brokerage: a 10-year T-Note (semi-annual coupons), a 52-week T-Bill
  already matured (settles on create), and an open 52-week T-Bill.
- Roth IRA: a 10-year TIPS position past its first rate period, which also
  makes the auto-buy toggle appear.

None of them withholds tax; that needs a `pl_` product or a manual rate in a
taxable account.
