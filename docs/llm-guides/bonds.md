# Working with bond positions

Reference for changes to bond positions. Covers the data model, how
positions feed balances and returns, the surfaces that show them, and the
gotchas worth knowing before you touch the code. Bonds are a preview feature:
`BondPositionsController` requires `preview_features_enabled?`, and so does
the "New bond" action in the account's activity menu.

## Architecture overview

```text
BondPositionsController#new / #create (turbo-frame: modal)
  → account.bond_positions.build(params) → before_validation applies the product
  → save_with_purchase_entry!  (purchase Transaction, extra: bond_position_id, then the position)

SettleMaturedBondPositionsJob (daily, config/schedule.yml), and any bond save
  → settle_if_matured!  (settlement Transaction dated the maturity date, closed_on)

HoldingsController#index
  → @bond_positions = open account.bond_positions purchased by today → bond_positions/_holding_row

BondPositionsController#show (drawer)
  → estimated_current_value, accrual_history

Balance::ForwardCalculator
  → Balance::SyncCache#bond_positions_value(date)  (added to the holdings value)
  → BaseCalculator#flows_for_date  (a purchase is a non-cash flow, like a buy)

Portfolio::FlowClassifier
  → a purchase is :internal (cash turning into a bond), in #classify and #sql_case
```

## Key files

- `app/models/bond_position.rb`: validations, the purchase and settlement
  entries, valuation.
- `app/jobs/settle_matured_bond_positions_job.rb`: the daily settlement run.
- `app/models/bond_position/accrual.rb`: the accrual steps behind both
  `estimated_current_value` and `accrual_history`.
- `app/models/bond_position/catalog.rb`: product presets.
- `app/models/account.rb`: `has_many :bond_positions`,
  `#supports_bond_positions?`, the currency guard.
- `app/models/account_provider.rb`: refuses to link an account holding bonds;
  `BondPositionLinkGuard` turns that refusal into a message in every link flow.
- `app/models/entry.rb`: `has_one :bond_position` and
  `has_one :settled_bond_position`, the managed-attribute guard.
- `app/models/transaction.rb`: `#bond_position_movement?`, `#bond_position`.
- `app/models/transfer.rb`: refuses a bond purchase as a transfer leg.
- `app/models/balance/sync_cache.rb`, `base_calculator.rb`,
  `forward_calculator.rb`: balance integration.
- `app/models/portfolio/flow_classifier.rb`: returns and the Investments totals.
- `app/views/bond_positions/`, `app/views/holdings/index.html.erb`,
  `app/views/transactions/` (bond icon, Bond pill, locked drawer),
  `app/javascript/controllers/bond_position_form_controller.js`.

## Data model

A position `belongs_to :account` (a manual investment account) and its
purchase entry (`entry_id`, NOT NULL, unique). It stores `subtype`
(`zero_coupon` or `fixed_coupon`), an optional `product_code`,
`purchased_on`, `amount` (the amount paid), `interest_rate` (percent a year),
`coupon_frequency`, `term_months`, `maturity_date`, and optional `cusip` and
`isin`. Once settled it also has `closed_on` (the maturity date) and
`settlement_entry_id`. The account and purchase-entry foreign keys cascade.
In Rails, deleting the purchase or the settlement entry deletes the position,
and the position deletes the other entry (`destroy_other_entries`), so no
cash movement outlives its bond.

Positions do not reuse `Holding`. Holdings are keyed to a `Security`, valued
at market price and materialized from `Trade` entries. A position has no
security or price and values itself from its own rate and maturity.

A product (`BondPosition::Catalog`) fixes the subtype, term and coupon
frequency; the form shows those fields locked. Week-based bills mature after
`term_days` (28 or 364 days). A zero-coupon bond always pays at maturity.
`maturity_date` is derived from the purchase date and term on every save.

`cusip` and `isin` are optional and not unique: the same bond can be held as
several positions. `product_code` is a preset key, not an identifier.

## Valuation

`estimated_current_value` is **accrued book value**: the amount paid plus
interest at the position's rate, to the valuation date or maturity, whichever
comes first. It never reflects a market price; the UI calls it book value.

`BondPosition::Accrual` steps through coupon periods (12 months for
`at_maturity`). Following actual/actual (ICMA), a full period earns
value × rate / periods per year, so a 4% semi-annual note earns exactly 2% a
period; a period cut short (today, or a maturity before the boundary) earns
that share by its days elapsed over the days in the period. `at_maturity`
bonds compound at each full period; coupon bonds earn simple interest and keep
their coupons in their value, since no coupon cash entry is booked. A bill's
discount to face value is not modelled: its rate accrues on the price paid.

Valuation and the drawer's history read the same steps. The accrual keeps the
state at each period boundary it reaches, so valuing a bond for every day of
a sync resumes from the last boundary.

## Settlement

`settle_if_matured!` runs from `SettleMaturedBondPositionsJob` each day, and
at the end of `save_with_purchase_entry!` and `update_with_purchase_entry!`,
so a bond entered or corrected with a maturity already past settles at once.
Under the row lock it books a settlement entry dated the maturity date for
the maturity value (a negative `funds_movement` amount, `extra`
`bond_position_id` plus `bond_settlement: true`) and sets `closed_on`. From
`closed_on` the position no longer counts toward holdings (`held_on?`), so
value moves from the bond back into cash with no change in the account's
total. No tax is withheld.

A settled position is read-only: its settlement amount came from its terms.
`update_with_purchase_entry!` refuses it and the drawer hides the form.
Deleting it removes the purchase and settlement entries too. Settled
positions drop out of the holdings list; the settlement entry's "View bond"
link still opens them.

## Balance and returns

- `Balance::SyncCache` adds the value of positions held on each date to that
  day's holdings value.
- A transaction whose `extra` has `bond_position_id` is a bond purchase or
  settlement. It is a non-cash flow, like a buy or a sale: value moves
  between cash and holdings.
- The forward calculator runs through the last maturity date (or today), so
  accrual shows up on days without entries.
- `Portfolio::FlowClassifier` classifies a purchase or settlement as
  `:internal`, so returns and the Investments totals count neither as a
  withdrawal or deposit.
- `Account#convert_scheduled_entry_amount` skips a future-dated purchase.

The `extra` key is the contract between the position and these readers. Keep
it when changing how entries are created.

## Gotchas

A purchase or settlement entry changes only through its position. `Entry`
rejects updates to its date, amount, currency, account, `excluded`, parent or
transaction kind, or to its bond keys in `extra`, unless `bond_position_write`
is set (only `BondPosition#update_with_purchase_entry!` sets it). The transaction drawer
locks those fields and replaces its settings with a "View bond" link. Bulk
edits skip the date, convert-to-trade refuses it, transfer auto-matching
ignores it, and `Transfer` refuses it as a leg.

Bond entries can't be categorized (`Transaction#category_editable?`), and
their `funds_movement` kind keeps them out of income and spending.

An account's currency can't change while it holds bond positions, because a
position's amounts have no currency of their own. Linking a provider is
refused for the same account: the provider would report the bonds as
securities and they would count twice.

The purchase entry's name follows the bond's type only while it is the
generated name, in any locale; a name the user gave it is kept.

Family exports don't include positions yet, only their entries; the export
dialog says so to families holding bonds. Restoring them from an export is
not built yet.
