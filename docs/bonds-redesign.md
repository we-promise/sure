# Bond modeling redesign — bonds as positions, not a separate account type

**Status:** proposed. Supersedes the account-type approach taken in PR #4069,
which is postponed pending this redesign (maintainer agreed 2026-10).

This note captures *why* the separate `Bond` account type should be replaced,
what the target model is, and what a migration would touch. It is analysis
only — no code or schema here. The concrete follow-ups that still apply after
the redesign (positions tab, coupon cash-flow accounting) live in
`docs/bonds-followups.md`.

## Summary

PR #4069 modeled bonds as a dedicated `Bond` accountable with `BondLot` records
hanging off it. The intent should instead be:

1. **Bonds are a position/holding kind that can live in any investment
   account**, alongside security holdings (ETFs, stocks) and cash.
2. **Tax-advantaged treatment is an account-level attribute** (a wrapper),
   independent of what the account holds.

The driving real-world case: a tax-advantaged retirement account (e.g. a US
IRA, or the Polish IKE/IKZE the original feature targeted) that holds **TIPS /
inflation-linked bonds alongside ETFs and other securities in one account**.
The current model cannot represent this, because "bond-ness" is forced to be an
account-wide property.

## Why the separate `Bond` account type is the wrong seam

Inspecting the `Bond` accountable (`app/models/bond.rb`), almost none of its
state is genuinely account-level:

- **Template defaults** (`subtype`, `rate_type`, `coupon_frequency`,
  `interest_rate`, `term_months`) exist only to pre-fill a new lot's form
  (`BondLotsController#new` copies them; `BondLot#inherit_defaults_from_bond`
  applies them). Each `BondLot` stores its own authoritative copy. These are
  UX convenience, not real state.
- **The tax wrapper** (`tax_wrapper` none/IKE/IKZE, `auto_buy_new_issues`,
  `tax_exempt_wrapper?`) is the one genuinely account-level concept — but it is
  misplaced. IKE/IKZE are Poland's tax-advantaged *account* wrappers, directly
  analogous to a US IRA/Roth/HSA. A wrapper describes the account, not the
  instrument, and should apply to every position the account holds.

So the `Bond` type conflates two orthogonal ideas:

- **"this account is tax-advantaged"** — a wrapper; belongs on the account and
  applies to everything in it.
- **"this holds bonds"** — a position type; belongs on the holding/lot.

Welding them into one accountable type is why bond behavior leaks into shared
code as `account.bond?` type-checks (the review concern on #4069, partially
mitigated by the `holdings_value_resolver` / `activity_action` seams but not
removed at the root). It is also why a mixed IRA cannot be modeled.

## Target model

### Bonds as positions in an investment account

Mirror the existing security-position machinery rather than a parallel account
type:

- Today, an `Investment` account holds securities via `Holding`
  (`belongs_to :account, :security`) and records buys/sells via `Trade`
  (an `Entry` entryable, `belongs_to :security`).
- A bond position should be a peer concept: a lot that `belongs_to :account`
  (directly, or via a position record), carrying the bond lifecycle fields that
  currently live on `bond_lots` (`purchased_on`, `amount`, `term_months`,
  `maturity_date`, `rate_type`, `coupon_frequency`, `interest_rate`,
  inflation-linked fields, `issue_date`, `units`, `nominal_per_unit`,
  settlement fields, `requires_rate_review`, `auto_close_on_maturity`).
- Its purchase/settlement entries and the accrual engine
  (`BondLot#estimated_current_value`, `capitalization_history`,
  `settle_if_matured!`) carry over largely intact — they already operate per
  lot, not per account.

The balance layer then stops branching on account type entirely: the holdings
value for an investment account becomes "sum of security-holding market values
+ sum of bond-position accrued values", and the `account.bond?` /
`holdings_value_resolver` seams collapse into the normal investment path.

### Tax treatment as an account-level wrapper

There is already a precedent to follow: `Crypto` defines
`enum :tax_treatment, { taxable:, tax_deferred:, tax_exempt: }`
(`app/models/crypto.rb`), and `Family` already derives tax treatment from
investment subtypes (`app/models/family.rb`). The IKE/IKZE wrapper should
become an account-level tax-treatment attribute on investment accounts (or a
shared concern), applied to the whole account regardless of whether it holds
ETFs, bonds, or cash. `BondLot#tax_strategy` / `tax_rate` / settlement tax
withholding would read from the account's wrapper instead of being a
bond-only notion.

## What a migration would touch

This is a breaking data-model change, so plan an expand/contract migration:

- **Data**: existing `Bond` accounts + their `bond_lots` must migrate to
  investment accounts holding bond positions. Decide the mapping: likely each
  `Bond` account becomes an `Investment` account (preserving its tax wrapper as
  the new account-level tax-treatment attribute), and each `BondLot` becomes a
  bond position on that account. This is a forward migration with no clean
  rollback once lots are re-parented — gate it behind the usual
  `pg_ha_migrations` / `strong_migrations` safety and verify on a
  migrations-built DB, not a drifted dev DB.
- **Models**: remove the `Bond` accountable (or keep it only as a transitional
  shim); re-home `BondLot` under the account/holding graph; move the balance
  seams back into the shared investment path; move tax-wrapper logic to the
  account level.
- **Controllers/routes/views**: `BondLotsController`'s `account.bond?` guard and
  the type-specific activity-menu branch go away; bond purchase becomes one of
  the activity actions available on any investment account. The positions tab
  work in `docs/bonds-followups.md` folds into the normal investment holdings
  tab rather than a bond-only tab.
- **Demo data**: the `generate_bond_lots!` generator (added in #4069 on a
  separate `Bond` account) should create bond positions inside an existing
  investment account instead.
- **i18n / tests**: bond locale keys and the bond-account test fixtures move to
  the investment context.

## Relationship to PR #4069

The #4069 work is not wasted:

- The **accrual / settlement engine** (`BondLot#estimated_current_value`,
  `capitalization_history`, `settle_if_matured!`, rate-review handling) is the
  hard part and carries forward largely as-is.
- The **combobox dark-theme CSS fix** on that branch is unrelated to bonds and
  can be preserved independently.

What changes is the *attachment point*: bonds become positions within an
investment account, with tax treatment as an account wrapper — not a separate
account type. Postponing #4069 avoids shipping, migrating users onto, then
migrating them off a `Bond` account type.

---

# Step 1 — schema / model shape

Concrete starting design for the positions model. This is a proposal to build
on, not final. It is informed by the existing positions graph:

- `Holding` (`belongs_to :account, :security`) is a point-in-time snapshot of a
  **tradeable security** position, materialized from `Trade` entries and valued
  at market price.
- `Trade` is an `Entry` entryable (`belongs_to :security`) recording a buy/sell.

A bond lot is **not** a tradeable-security position: it has no `Security`, no
market price, and carries its own rate/maturity/accrual. So it should not be
forced through `Security`/`Holding`. It stays a self-contained lot — but
re-parented from `Bond` to the **account** directly.

## The position table

Rename/re-parent `bond_lots` → a bond position keyed to the account. Keep every
lifecycle column from the #4069 `bond_lots` table (they are per-lot and
unchanged): `purchased_on`, `amount`, `term_months`, `maturity_date`,
`issue_date`, `units`, `nominal_per_unit`, `rate_type`, `coupon_frequency`,
`interest_rate`, `first_period_rate`, `inflation_margin`,
`inflation_rate_assumption`, `cpi_lag_months`, `early_redemption_fee`,
`subtype`, `product_code`, `auto_close_on_maturity`, `requires_rate_review`,
`closed_on`, `settlement_amount`, `tax_withheld`, plus the `entry_id` link to
the purchase entry and all the existing check constraints.

Add two new nullable instrument-identifier columns (see "Instrument
identifiers" below): `cusip`, `isin`.

The single structural change:

```
- belongs_to :bond            # the Bond accountable (removed)
+ belongs_to :account         # any investment account
```

Two viable table options:

1. **New `bond_positions` table** (recommended) — a direct rename of
   `bond_lots` with `bond_id` replaced by `account_id`. Cleanest: the engine
   (`BondLot#estimated_current_value` etc.) moves over near-verbatim onto a
   `BondPosition < ApplicationRecord` model. One `account_id` + indexes +
   the existing check constraints. The staged `app/models/bond_lot.rb` is the
   starting material for `app/models/bond_position.rb`.
2. **Extend `holdings`** — reuse the holdings table with nullable bond fields.
   Rejected: holdings are security-keyed, market-priced, and materialized from
   trades; bonds share none of that. Overloading `holdings` would spread
   `if bond?`-style nullability across the holdings/materializer path — the
   same anti-pattern we are removing, one level down.

Go with option 1.

## Where the `Bond::` constants move

The staged `bond_lot.rb` references six `Bond::` constants that no longer have
a `Bond` model to live on: `SUBTYPES`, `RATE_TYPES`, `COUPON_FREQUENCIES`,
`PRODUCT_DEFAULTS`, `INFLATION_LINKED_SUBTYPES`, `LEGACY_SUBTYPE_ALIASES`
(plus `PRODUCT_LABELS`). These are instrument taxonomy, not account state, so
they belong with the position:

- Move them onto `BondPosition` (or a `BondPosition::Taxonomy` concern if the
  model gets large), and update the references in the engine accordingly.
- `TAX_WRAPPERS` / `TAX_STRATEGIES` do **not** move here — they are the
  account-wrapper concern (next section).

## Instrument identifiers (CUSIP / ISIN)

Neither #4069 nor the current `Security` model tracks a bond identifier. The
`bond_lots` table has only `product_code` (a preset *template* key like
`us_t_bill_4w` / `pl_eod`, not a security identifier), and `Security` keys on
ticker + exchange MIC — neither is a CUSIP/ISIN.

Add nullable `cusip` and `isin` string columns to `bond_positions`, surfaced in
the bond form as optional fields. They are cheap to add now and are the natural
key a future market-price feed would use to value a specific bond (see the
valuation note below). Keep them optional — a manually-entered savings bond or
a non-US instrument may have one, the other, or neither. Validate format
loosely if at all (CUSIP is 9 chars, ISIN 12); do not make them required or
unique at the schema level, since the same bond can legitimately appear as
separate lots.

## Valuation: accrued book value vs. mark-to-market

**Important expectation-setter.** `estimated_current_value` (the #4069 engine,
carried into `BondPosition`) computes **accrual-based book value**: principal
plus interest accrued at the bond's *own* coupon/stated rate (with the
inflation adjustment for inflation-linked bonds), day-counted to the valuation
date. This value only ever rises toward the redemption value; it never reflects
a market-driven markdown.

This is **not** the same as the "current value" a brokerage (e.g. Wells Fargo)
shows, which is **mark-to-market**: the bond's remaining cash flows discounted
at the *current market yield* for that bond. When market rates rise, a
brokerage's current value falls below par even while interest accrues; the
accrual engine does not model that.

So as designed, a bond position tracks *what the bond is worth held to maturity
on its own terms*, not its current secondary-market price. For TIPS, the
inflation adjustment to principal **is** modeled (the inflation-linked path),
but the market-yield markdown is not.

True current-yield / mark-to-market valuation is a **distinct future
capability**, deliberately out of scope here, and would require two things that
do not exist today:

1. A **per-bond market price or yield feed**, keyed by `cusip`/`isin`. This is
   a harder data-provider problem than equity tickers — individual bond CUSIPs
   are poorly covered by the price providers this app already integrates.
2. A **present-value / yield-to-maturity discounting model** layered onto (or
   alongside) the accrual engine, valuing a position from the current market
   yield rather than its stated rate.

The `cusip`/`isin` columns above intentionally leave room for (1). Until both
exist, surface the engine's output honestly as accrued/book value, not as a
market quote, so users are not misled into expecting a brokerage-style current
price.

## Tax treatment as an account-level wrapper

Precedent already exists: `Crypto` defines
`enum :tax_treatment, { taxable:, tax_deferred:, tax_exempt: }`
(`app/models/crypto.rb`), and `Family` derives tax treatment from investment
subtypes (`app/models/family.rb`). The IKE/IKZE wrapper from #4069's `Bond`
model generalizes to this:

- Put a tax-treatment / wrapper attribute at the **account (or Investment
  accountable) level**, applied to the whole account regardless of what it
  holds (TIPS, ETFs, cash). IKE/IKZE and US IRA/Roth/HSA are all the same kind
  of thing: an account wrapper.
- `BondPosition` settlement reads `tax_strategy` / `tax_rate` / withholding
  **from the account's wrapper** rather than owning them. A standard taxable
  account withholds on gains; a tax-exempt wrapper does not — exactly the
  `tax_exempt_wrapper?` logic from #4069, relocated to the account.

## Balance integration (no `account.bond?`)

With bonds as positions on an investment account, the balance layer stops
branching on account type:

- An investment account's holdings value becomes
  `Σ security-holding market values + Σ bond-position accrued values`
  (`BondPosition#estimated_current_value`). No separate `Bond` holdings path.
- The `holdings_value_resolver` / `includes_lot_linked_cash_flows?` /
  `activity_action` seams added to `Accountable` in #4069 are **not needed** —
  the investment path already handles securities, and bond positions fold into
  it. The `account.bond?` checks disappear at the root.
- "Add bond purchase" becomes one of the activity actions available on any
  investment account, alongside "new trade" / "new transaction".

## Migration shape (expand/contract)

Breaking data change — plan it as forward-only with a verified cutover:

1. **Expand**: create `bond_positions` (+ indexes, check constraints). Add the
   account-level tax-wrapper attribute to investment accounts.
2. **Backfill**: for each existing `Bond` account, convert it to an
   `Investment` account (carrying its `tax_wrapper` into the new account
   attribute), and re-parent each `bond_lot` to a `bond_position` on that
   account (`account_id` = the converted account, preserving `entry_id` and all
   lifecycle fields). Re-point the purchase/settlement entries' account to the
   converted account.
3. **Contract**: drop `bond_lots` and the `Bond` accountable once the backfill
   is verified.

Gate with `pg_ha_migrations` / `strong_migrations`, build the verification DB
from migrations (not a drifted dev DB), and assert the converted position set
equals the original lot set (count + per-field) before the contract step. There
is no clean rollback once lots are re-parented, so the backfill must be
idempotent and verified in both directions before the drop.

## Suggested implementation order

1. Create `bond_positions` migration + `BondPosition` model (re-parent the
   staged `bond_lot.rb`: `belongs_to :account`, relocate `Bond::` constants,
   add nullable `cusip` / `isin`). Get `bond_position_test.rb` (from the staged
   `bond_lot_test.rb`) green against the new parent — this proves the engine
   survives re-parenting.
2. Add the account-level tax wrapper; wire settlement tax to it.
3. Fold bond-position valuation into the investment balance path.
4. Controllers/routes/views: bond purchase as an investment-account activity
   action; positions surface in the investment holdings tab (folds in the
   `docs/bonds-followups.md` positions-tab work).
5. Backfill migration for any existing `Bond`-account data.

## Step 1 status (done) and deferred items

Step 1 is implemented on `feat/bond-positions`: `bond_positions` migration +
`BondPosition` model (engine re-parented to `belongs_to :account`, `Bond::`
constants relocated onto `BondPosition`, `cusip`/`isin` added),
`bond_position_test.rb` green (43 runs, 164 assertions), the settlement job
re-pointed to `BondPosition`, and `Entry` carries the settled-position deletion
guard. Carried into later steps:

- **Step 2 (done):** `Investment` gained `ike` (tax_exempt) and `ikze`
  (tax_deferred) subtypes. Settlement withholds nothing in *any* non-taxable
  wrapper (exempt, deferred or advantaged), not only tax-exempt ones — gains
  inside an IRA/IKZE aren't taxed at maturity either. Auto-buy reinvestment is
  re-enabled behind `investments.auto_buy_new_bond_issues` (default false): an
  opted-in account rolls a matured inflation-linked position into a new issue
  when proceeds cover at least one unit. Unlike #4069 it is not restricted to
  tax-exempt wrappers — the flag is an explicit opt-in, and proceeds are
  already net of any tax withheld.
- **Step 3 (done):** `Balance::SyncCache` adds held positions' accrued value to
  each day's holdings value; bond purchase/settlement transactions count as
  non-cash flows alongside trades; the forward calculator runs through today
  while a position is open. No `account.bond?` branching anywhere.
- **Step 4 (done):** "New bond" is an activity action on **manual** investment
  accounts only — a linked brokerage reports bonds as securities, so a manual
  position there would double-count (matching by CUSIP/ISIN is a follow-up).
  Open positions render in the holdings tab; settled positions are read-only.
- **Settlement entry metadata keys stay `bond_lot_id` / `bond_lot_settlement`**
  verbatim — the balance layer keys on them, so renaming is a separate,
  coordinated change, not a Step 1 cleanup.
- **The Entry guard uses a literal error string**, not an i18n key
  (`entries.destroy.blocked_settled_bond_lot` does not exist on this branch).
  Add the locale key when the bond views/controllers land (Step 4).
- The staged `app/models/bond_lot.rb`, `test/models/bond_lot_test.rb`, and the
  `bond_lots/`-named views/JS/locale are **starting material still on the
  branch** — remove or rename them to the `bond_position` naming as their
  Step 4 equivalents are built.

