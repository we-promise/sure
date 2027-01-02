# Refunds

Two facts describe a refund, each with one job:

- The `refund` kind on a transaction says the incoming money is spending
  given back, not income. It needs no purchase: the purchase may not be
  imported yet.
- A Refund link says which purchase the money came back for.

A [Refund](../../app/models/refund.rb) links an incoming transaction (the
refund, `inflow_transaction`) to the earlier purchase it gives money back for
(`outflow_transaction`). It sits beside [Transfer](../../app/models/transfer.rb)
and follows the same shape: a join row between two transactions, a `pending` or
`confirmed` status, and a [RejectedRefund](../../app/models/rejected_refund.rb)
for suggestions the user turned down. The transaction side lives in
[Transaction::Refundable](../../app/models/transaction/refundable.rb).

## Rules

- Only incoming money can have the `refund` kind
  (`Transaction#refund_is_money_in`). A transaction has one kind, so a refund
  is never also one-time or a transfer leg.
- A confirmed link gives its refund the kind (`Refund#mark_inflow_as_refund`)
  and unlinking leaves it: the money is still a refund, only without a
  purchase. `Transaction#refund?` reads the kind, `#linked_refund?` the
  confirmed link. While linked the kind is kept, without an error, against a
  change to another non-transfer kind.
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

- Amount and date changes keep the link, from a sync or a user's edit alike.
  Refunds that then exceed the purchase are flagged by
  `Transaction#over_refunded?`, so the UI can warn.
- A sign flip on either side, or either side becoming a transfer leg, removes
  the link and records a `DebugLogEntry` in the `refunds` category; a refund
  whose money no longer comes in also loses the kind. A save that flips the
  sign locks the transaction before it updates the entry: every refund path
  locks transactions first, then entries. The entry's hooks live in
  [Entry::RefundLinked](../../app/models/entry/refund_linked.rb).
- The cap error names the amount left only to a user who can see every refund
  involved (`Refund.accounts_visible?`); anyone else gets the same rule
  without the figure.
- Deleting either transaction deletes the link (`dependent: :destroy`, and
  `on_delete: :cascade` on both foreign keys); the other side stands alone.

## Neighbouring features

- `Transfer` refuses a refund-linked leg, on create and again on confirm, so a
  pending transfer suggestion can't take over a leg linked since. It takes
  `FOR KEY SHARE` on both legs first, which conflicts with `Refund.lock_legs`,
  so a transfer and a refund link can't both pass their checks. Auto transfer
  matching skips refunds and refund-linked legs, and skips just the pair when
  a link lands mid-run. Matching a refund with no link as a transfer by hand
  is allowed: the transfer sets the kind. The "set as transfer" rule action
  leaves them alone without failing the run, also when a link lands after its
  check.
- `Transaction#splittable?` is false for either side of a link.
- Editing, unsplitting or deleting a split is refused while a part has a
  confirmed refund link (`Entry::SplitPartRefundLinkedError`, a
  `SplitPartTransferredError`), since replacing the part would delete the link
  unasked. A pending suggestion on a part goes with it.
- Creating, confirming or destroying a link touches both entries, because
  report caches key on `Family#entries_cache_version`.
