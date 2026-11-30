# Bond positions — design

How bonds are modeled, and why. Work that is still open is tracked in
[`docs/bonds-followups.md`](bonds-followups.md).

## Summary

1. **Bonds are positions held inside an investment account**, alongside
   security holdings (ETFs, stocks) and cash. They are not a separate account
   type.
2. **Tax treatment comes from the account** (its wrapper), not from the bond,
   and applies to everything the account holds.

The case that drives this is a tax-advantaged account, such as a US IRA or a
Polish IKE/IKZE, that holds inflation-linked bonds next to ETFs. A dedicated
bond account type cannot represent that, because it makes "holds bonds" a
property of the whole account. It would also spread `account.bond?` checks
through shared balance and activity code.

## The `BondPosition` model

A bond position `belongs_to :account` (an investment account) and carries its
own lifecycle: `purchased_on`, `amount`, `term_months`, `maturity_date`,
`issue_date`, `units`, `nominal_per_unit`, `rate_type`, `coupon_frequency`,
`interest_rate`, the inflation-linked fields (`first_period_rate`,
`inflation_margin`, `inflation_rate_assumption`, `cpi_lag_months`),
`early_redemption_fee`, settlement fields (`closed_on`, `settlement_amount`,
`tax_withheld`) and an `entry_id` link to its purchase entry.

Bond positions do not reuse `Holding`. Holdings are keyed to a `Security`,
valued at market price and materialized from `Trade` entries. A bond position
has no `Security` or market price, and values itself from its own rate and
maturity. Putting bond fields on `holdings` would make most of its columns
nullable and push bond checks into the holdings materializer.

Instrument taxonomy lives on `BondPosition`: `SUBTYPES` (zero coupon, fixed
coupon, inflation-linked, savings, other), `RATE_TYPES`, `COUPON_FREQUENCIES`,
and product presets (`PRODUCT_DEFAULTS` / `PRODUCT_LABELS`, e.g.
`us_t_bill_52w`, `us_tips_10y`, `pl_eod`). A preset only pre-fills a new
position; each position stores its own authoritative values.

### Instrument identifiers

`cusip` and `isin` are optional and not unique, because the same bond can be
held as several positions. They are the natural key for matching a provider's
holding or a future price feed. `product_code` is a preset key, not an
identifier.

## Valuation: accrued book value vs. mark-to-market

`estimated_current_value` computes **accrued book value**: principal plus
interest accrued at the bond's own rate, with the inflation component for
inflation-linked bonds, day-counted to the valuation date. It only rises
towards the redemption value and never reflects a market-driven markdown.

A brokerage usually shows **mark-to-market** value instead: the remaining cash
flows discounted at the current market yield. When rates rise, that value
falls below par even while interest accrues. The accrual engine does not
model this.

So a bond position shows what the bond is worth held to maturity on its own
terms, not its current secondary-market price. Market valuation would need a
per-CUSIP/ISIN price or yield feed, which the existing price providers cover
poorly, and a discounting model alongside the accrual engine. Until then the
UI labels the value as book value, not as a quote.

The engine models inflation-linked bonds as earning inflation plus a margin
each period, which matches Polish retail treasury bonds. US TIPS and I bonds
are approximated; see the follow-ups.

## Tax treatment

The account's wrapper decides whether settlement withholds tax:

- In any non-taxable wrapper (`tax_exempt`, `tax_deferred` or
  `tax_advantaged`, e.g. Roth IRA, traditional IRA, ISA, IKE, IKZE, HSA), a
  position is forced to the `exempt` strategy and nothing is withheld.
- In a taxable account, settlement withholds `tax_rate` percent of the gain.
  The rate defaults to 19% for Polish products, where capital gains tax is
  withheld at redemption, and to 0% for everything else. Users can override
  it per position.

`Investment` has `ike` (tax-exempt) and `ikze` (tax-deferred) subtypes for the
Polish wrappers.

## Settlement and reinvestment

`SettleMaturedBondLotsJob` settles matured positions with
`auto_close_on_maturity`. It books a settlement transaction for the net
proceeds, and records `closed_on`, `settlement_amount` and `tax_withheld`.
Purchase and settlement transactions carry the position id in their `extra`
metadata under `bond_lot_id` / `bond_lot_settlement`; the balance layer keys
on these.

A settled position and its entries are read-only. `Entry` refuses to delete a
purchase or settlement entry of a settled position, except when the whole
account is being destroyed.

When the account has `auto_buy_new_bond_issues` on, a matured
inflation-linked position rolls into a new issue if the proceeds cover at
least one unit, flagged for rate review. The setting is offered on manual
accounts holding an open inflation-linked position, and stays visible while
it is on.

## Balance integration

There is no `account.bond?` branching:

- `Balance::SyncCache` adds the accrued value of positions held on each date
  to that day's holdings value.
- Bond purchase and settlement transactions count as non-cash flows, like
  trades: a purchase moves value from cash into holdings, and settlement moves
  it back.
- The forward calculator runs through today while any position is open, so
  accrual keeps appearing between entries.

## Where positions can be added

"New bond" is an activity action on **manual** investment accounts only
(`Account#supports_bond_positions?`). A linked brokerage already reports the
bonds it holds as securities, so a manual position there would be counted
twice. Matching positions to provider holdings by CUSIP/ISIN is a follow-up.

Open positions appear in the investment account's holdings tab. Settled
positions are reachable through their settlement entry in the activity feed.
