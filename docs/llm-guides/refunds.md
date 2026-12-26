# Refunds

A [Refund](../../app/models/refund.rb) links an incoming transaction (the
refund, `inflow_transaction`) to the earlier purchase it gives money back for
(`outflow_transaction`). It sits beside [Transfer](../../app/models/transfer.rb)
and follows the same shape: a join row between two transactions, a `pending` or
`confirmed` status, and a [RejectedRefund](../../app/models/rejected_refund.rb)
for suggestions the user turned down. The transaction side lives in
[Transaction::Refundable](../../app/models/transaction/refundable.rb).

## Rules

- A refund always has a purchase. There is no refund kind and no unlinked
  refund: an incoming transaction without a link is ordinary income.
- One refund links to one purchase; a purchase can have many refunds. A credit
  that covers several purchases is split first, and each part is linked.
- Both sides belong to the same family; they may be in different accounts and
  currencies.
- The refund is money coming in (negative entry amount) and the purchase money
  going out (positive). Neither may be a transfer leg, a split parent, pending
  or excluded. A split part can be linked on either side.
  `Transaction#refund_link_blocker` returns the reason a transaction can't be
  linked, for both validation and the link dialog.
- The refund is dated on or after its purchase.
- Confirmed refunds on a purchase add up to at most the purchase amount, each
  converted to the purchase's currency at the refund's date. The cap holds for
  a refund in the purchase's currency. A refund in another currency may go
  over, since the rate alone can tip a full refund past the purchase;
  `Transaction#over_refunded?` flags it so the UI can warn. When a rate is
  missing the link is allowed and `Refund#cap_unverified?` is set.
- `Refund.link!` and `#confirm!` lock both transactions first
  (`Refund.lock_legs`), so two links to one purchase can't both pass the cap
  and a split can't land between the check and the insert.
- A confirmed link copies the purchase's category to the refund unless the
  refund's category is locked: `Refund.link!` when it creates one, `#confirm!`
  when a suggestion is confirmed. Creating a pending suggestion copies nothing.

## When the rules run

The rules run when a link is created, moved or confirmed, not on every later
save. A bank sync that edits either side afterwards must never make the link,
or the entries, unsavable:

- Amount and date changes from a sync keep the link. The purchase's net cost
  is clamped at zero.
- A sign flip on either side, or either side becoming a transfer leg, removes
  the link and records a `DebugLogEntry` in the `refunds` category. A save
  that flips the sign locks the transaction before it updates the entry: every
  refund path locks transactions first, then entries.
- User edits save with the `:user_edit` validation context: the transaction
  drawer, the API update and bulk update. It adds
  `Entry#refund_link_rules_still_hold`: a purchase can't drop below what was
  refunded or move after its first refund, and a refund can't move before its
  purchase or above what is left. Only the changed attribute is checked, the
  amount cap only within one currency, and a blank amount or date is left to
  the presence validations. It locks the transaction (and a refund's purchase)
  first, like `Refund.lock_legs`, and the link checks re-read both entries, so
  an edit and a new link can't each pass against the other's old values.
  A bulk date change saves the legs in an order that never passes through an
  invalid state (`Entry.bulk_save_order`), so both legs can move together.
- An error that quotes refunded totals or dates (the cap, a purchase edit)
  names them only to a user who can see every refund involved
  (`Refund.accounts_visible?`); anyone else gets the same rule without the
  figures.
- Deleting either transaction deletes the link (`dependent: :destroy`, and
  `on_delete: :cascade` on both foreign keys); the other side stands alone.

## Accounting

A confirmed refund counts through its purchase. The purchase is reported at its
net cost: its amount less what its confirmed refunds gave back, each refund
converted to the family currency at its own date, never below zero. The
refund's own row is left out of every report. So the money is never income, and
it lowers spending in the purchase's month, category, tags and account; account
balances are untouched. A pending (suggested) refund changes nothing, and an
excluded, pending or future-dated refund gives nothing back yet. An excluded
purchase takes its refunds out of reports with it.

A link counts only when the report covers both accounts: the member can see
them, they are included in reports and not tax-advantaged, and, for household
insights, both are shared. Otherwise each side is reported as if unlinked, so
a refund in an account someone can't see never changes what they see.

- `IncomeStatement::ScopedTransactionsQuery` does this for every income
  statement query: `converted_amount_sql` nets the purchase and
  `confirmed_refund_excluded_sql` drops the refund row. `Totals`
  (through `reportable_conditions_sql`), `FamilyStats`, `CategoryStats` and
  `DailyExpenseTotals` all use them, so budgets, the dashboard, both Sankeys
  and insights follow. A new query over income or expenses must use both.
- An account filter narrows the link rule too: `IncomeStatement#totals_for`,
  `#monthly_income_expense_totals` and `#reportable_currencies` pass their
  `account_ids` on as the covered accounts. `FamilyStats` and `CategoryStats`
  count accounts of any status, so the other side of a link is held to the
  same rule (`linked_account_status_sql`).
- The Reports page builds some breakdowns in Ruby. They use
  `Transaction.excluding_refunds_given_back(purchase_account_ids:)`, which
  keeps the row of a pending or future-dated refund as `refunded_totals`
  counts nothing for it, and pass
  `Refund.refunded_totals(account_ids:)` to
  `ReportsController#report_amount_converter`, both with the report's accounts
  (`report_account_ids`, narrowed by the account filter).
- `IncomeStatement::Totals#currencies` includes the currencies of refunds that
  lower a purchase, so a check for missing rates sees a refund's currency.

## Neighbouring features

- `Transfer` refuses a refund-linked leg, on create and again on confirm, so a
  pending transfer suggestion can't take over a leg linked since. It takes
  `FOR KEY SHARE` on both legs first, which conflicts with `Refund.lock_legs`,
  so a transfer and a refund link can't both pass their checks. Auto transfer matching skips refund-linked legs, and skips
  just the pair when a link lands mid-run. The "set as transfer" rule action
  leaves them alone without failing the run, also when a link lands after its
  check.
- `Transaction#splittable?` is false for either side of a link.
- Editing, unsplitting or deleting a split is refused while a part has a
  confirmed refund link (`Entry::SplitPartRefundLinkedError`, a
  `SplitPartTransferredError`), since replacing the part would delete the link
  unasked. A pending suggestion on a part goes with it.
- Creating, confirming or destroying a link touches both entries, because
  report caches key on `Family#entries_cache_version`.
