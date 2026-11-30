# Bond positions — follow-ups

Work deliberately left out of the initial bond-positions change, tracked here
so it is not lost. Bonds are `BondPosition` records held inside investment
accounts, with tax treatment read from the account's wrapper; the design is in
[`docs/bonds-redesign.md`](bonds-redesign.md).

The current accrual engine was built around Polish retail treasury bonds
(EDO/COI-style: a yearly rate of inflation plus a margin). Fixed-coupon bonds
and bills fit it well. US inflation-linked Treasuries (TIPS, I bonds) work
differently, and several items below exist to model them accurately.

## TIPS: index-ratio accrual

**Status:** open. The `us_tips_10y` preset is an approximation today.

`estimated_current_value` treats an inflation-linked position as earning
`inflation + margin` as an annual rate on the original principal, with
periodic coupons retained as simple interest. TIPS instead work like this:

- **Principal is indexed.** Adjusted principal = face × index ratio, where the
  index ratio is reference CPI on the date ÷ reference CPI at the dated date.
  Inflation compounds into principal; it is not paid out.
- **Coupons are on adjusted principal.** Each semi-annual coupon is
  `real rate / 2 × adjusted principal` on the coupon date, so coupons grow with
  inflation.
- **Reference CPI** is CPI-U (non-seasonally adjusted) with a 3-month lag,
  linearly interpolated daily between months, not a monthly step.
- **The deflation floor is on principal, at maturity only.** Repayment is the
  greater of adjusted principal and original face. There is no floor on the
  rate or on coupons, which do fall in deflation. Today
  `deflation_floor_applies?` only covers `pl_` products, and as a 0% floor on
  the rate.

The gap grows with term. At 3% CPI and a 1.5% real coupon, the engine values
a 10-year position at 1.45× principal against 1.52× for the real thing
(1.34× principal + 0.18× coupons). At 30 years it is 2.35× against 3.16×. The
engine also misattributes value between coupons and the maturity payment,
which matters to anything that projects cash flows (see "Projected cash-flow
schedule" below).

A TIPS-specific valuation path (selected by product or subtype) should compute
index ratios and adjusted principal directly, rather than reusing the
rate-per-period loop.

## Inflation index data (CPI-U and others)

**Status:** open.

`inflation_snapshot_for` only returns the position's manual
`inflation_rate_assumption`; no inflation series is imported. That means an
existing position's actual adjusted principal cannot be reproduced. Needed:

- A stored monthly index series per source, starting with US CPI-U NSA (BLS,
  also published on FRED), keyed by source and month. The source behind the
  existing `gus_sdp` value (Statistics Poland) would be the second.
- Valuation reads the published index for past dates. It falls back to the
  manual assumption only for months not yet published, and for future
  projections.
- `gus_inflation_source?` / the `gus_sdp` source currently have no code path
  that produces them. Either wire them to the imported series or remove them.

## US I bonds

**Status:** open. The `us_i_bond` preset is an approximation.

I bonds have a composite rate, `fixed + 2 × semiannual inflation + fixed ×
semiannual inflation`. It resets every six months from the issue month and
compounds semi-annually into value. They cannot be redeemed in the first 12
months, and redeeming before 5 years forfeits the last 3 months of interest.
The composite rate has a 0% floor. None of this is modeled specifically today,
and `early_redemption_fee` is a flat amount rather than an interest forfeit.

## Secondary-market purchases

**Status:** open.

The engine assumes a position is bought at par at issue. Bond ladders are
usually built from existing issues bought on the secondary market, where:

- the price differs from par (premium or discount), which affects return and,
  for tax, amortization or market discount;
- for TIPS, the index ratio at settlement is already above 1, so the purchase
  covers inflation-adjusted principal;
- accrued interest since the last coupon is paid to the seller on top of the
  price, and is recovered at the next coupon.

A position needs to record the clean price, the settlement date and the
accrued interest paid, and value from the instrument's dated date rather than
from `purchased_on`.

## Coupon cash-flow accounting

**Status:** open.

Periodic coupons (monthly / quarterly / semi-annual / annual) are **retained in
the position's value** as simple interest. `BondPosition#estimated_current_value`
keeps each coupon's accrued interest in the position's value through maturity,
so holdings, `total_return_amount` and settlement are internally consistent
and never drop a paid coupon into a void.

What's *not* modeled yet: a coupon payment is not booked as its own cash ledger
entry on the coupon date. Economically the coupon is treated as retained within
the position rather than paid out to the account's cash. A follow-up should
record each coupon as a cash `Transaction` on its payment date (likely a
scheduled job, mirroring `SettleMaturedBondLotsJob`), with idempotency and
reconciliation against the settlement entry. Once that lands,
`estimated_current_value` must stop retaining coupons that have been paid out
to cash, so they are not counted twice.

Only `at_maturity` coupons compound (reinvested); periodic coupons use simple
interest, which matches a non-reinvesting coupon bond.

For ladders, coupons are a large part of the income each year, so this
matters more than the balance impact alone suggests.

## Projected cash-flow schedule

**Status:** open.

Expose a position's future cash flows as data, e.g.
`BondPosition#projected_cash_flows(through:, inflation_assumption:)`. It would
return dated rows of `{ date, kind: coupon | principal, amount }`. For
inflation-linked positions it would use published index values where they
exist and the given assumption after that. This is the building block for:

- a ladder view: income per year across all positions, and gaps between
  maturities;
- retirement and cash-flow planning that treats a ladder as a known income
  floor;
- the coupon-booking job above, which can book rows as they come due.

## Tax detail beyond settlement withholding

**Status:** open.

Settlement models one tax event: a percentage of the gain withheld at
maturity, skipped inside any non-taxable wrapper. That matches Poland's
capital gains tax (Belka) on retail bonds. It does not describe US Treasuries,
where nothing is withheld, and:

- in a taxable account, the yearly TIPS inflation adjustment to principal is
  taxable as income in the year it accrues, even though it is only paid at
  maturity ("phantom income");
- T-bill discount is interest income at maturity or sale, and coupons are
  taxed when paid;
- Treasury interest is exempt from US state and local tax.

Rather than encode jurisdiction rules in the position, expose the yearly
components (coupons paid, inflation accretion, discount or premium accrual)
so reports and external tax or planning tools can apply their own rules.
Revisit the default `tax_rate` (19%) for non-Polish products as part of this,
if it has not been changed already.

## Mark-to-market valuation

**Status:** open. Out of scope for the initial change; see "Valuation: accrued
book value vs. mark-to-market" in [`docs/bonds-redesign.md`](bonds-redesign.md).

Positions show accrued book value (what the bond is worth held to maturity on
its own terms), not a secondary-market price. Market valuation needs a
per-CUSIP/ISIN price or yield feed and a discounting model.

## Positions / holdings tab

**Status:** open positions render as rows in the investment account's holdings
tab (`bond_positions/_holding_row`), each opening the position drawer.

Still open: a closed / settled section. Settled positions are only reachable
through their settlement entry in the activity feed today.

## Bonds on linked investment accounts (CUSIP/ISIN matching)

**Status:** open. Bond positions can only be added to **manual** investment
accounts (`Account#supports_bond_positions?`). A linked brokerage already
reports the bonds it holds as securities (valued at market price), so a manual
position on top would be counted twice in the balance.

To lift the restriction, match a bond position to the provider's holding by
identifier and count only one of them:

- `bond_positions` already has `cusip` / `isin` columns. `securities` has
  neither, and not every provider sends them, so this needs identifier columns
  on `securities` plus provider importers that populate them.
- When a position matches a provider holding, prefer the provider's market
  value for the balance and keep the position for its maturity/rate/tax
  details (settlement, accrual history, projected cash flows).
- Unmatched positions on a linked account are still ambiguous (the provider
  may report the bond as cash, or not at all) — decide whether to value them
  or show them as tracking-only.

## Performance

The accrual loops (`estimated_current_value`, `capitalization_history`)
advance period indices incrementally, so a single valuation is O(periods).
`Balance::SyncCache` values every held position on every day of the sync
window, and each call walks from `purchased_on`. Long-dated positions with a
full-history sync are therefore O(days × periods) per position. If that shows
up in sync timings, compute the daily series in one forward pass. The same
applies if a positions view renders many long-dated positions per request.
