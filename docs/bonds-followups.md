# Bond feature — follow-ups

Deferred work for the Bond Core feature (PR #4069). These were intentionally
kept out of the core PR to keep it reviewable; they are tracked here so they
are not lost.

> **Note (2026-10):** PR #4069's separate `Bond` account type is being
> superseded by a redesign — bonds as positions inside an investment account,
> with tax treatment as an account-level wrapper. See
> [`docs/bonds-redesign.md`](bonds-redesign.md). The items below still apply
> after the redesign, but their attachment point moves from a dedicated Bond
> account to the investment-account holdings path.

## Positions / holdings tab

**Status:** open positions shipped with the redesign (Step 4) — they render as
rows in the investment account's holdings tab
(`bond_positions/_holding_row`), each opening the position drawer.

Still open: a closed / settled section. Settled positions are only reachable
through their settlement entry in the activity feed today.

## Bonds on linked investment accounts (CUSIP/ISIN matching)

**Status:** deferred. Bond positions can only be added to **manual**
investment accounts (`Account#supports_bond_positions?`). A linked brokerage
already reports the bonds it holds as securities (valued at market price), so a
manual position on top would be counted twice in the balance.

To lift the restriction, match a bond position to the provider's holding by
identifier and count only one of them:

- `bond_positions` already has `cusip` / `isin` columns. `securities` has
  neither, and not every provider sends them, so this needs identifier columns
  on `securities` plus provider importers that populate them.
- When a position matches a provider holding, prefer the provider's market
  value for the balance and keep the position for its maturity/rate/tax
  details (settlement, accrual history).
- Unmatched positions on a linked account are still ambiguous (the provider
  may report the bond as cash, or not at all) — decide whether to value them
  or show them as tracking-only.

## Coupon cash-flow accounting

**Status:** deferred to a follow-up PR.

Periodic coupons (monthly / quarterly / semi-annual / annual) are **retained in
the bond's value** as simple interest — `BondLot#estimated_current_value` keeps
each coupon's accrued interest in the lot's value through maturity, so holdings,
`total_return_amount`, and settlement are internally consistent and never drop a
paid coupon into a void.

What's *not* modeled yet: a coupon payment is not booked as its own cash ledger
entry on the coupon date. Economically the coupon is treated as retained within
the position rather than paid out to the account's cash. A follow-up should
record each coupon as a cash `Transaction` on its payment date (likely a
scheduled job, mirroring `SettleMaturedBondLotsJob`), with idempotency and
reconciliation against the settlement entry. If that lands, the retained-coupon
simple-interest model in `estimated_current_value` should move to not
double-count coupons that have been paid out to cash.

Only `at_maturity` coupons compound (reinvested); periodic coupons use simple
interest, which matches a non-reinvesting coupon bond.

## Accrued value and performance (shipped in #4069, noted for context)

- Bond holdings now reflect accrued value over the lot's life via
  `BondLot#estimated_current_value` (not flat principal).
- The accrual loops (`estimated_current_value`, `capitalization_history`) were
  made O(n) by advancing period indices incrementally. If a positions tab or
  per-lot detail view renders many long-dated lots per request, re-check
  whether additional memoization is warranted.
