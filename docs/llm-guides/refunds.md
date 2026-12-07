# Purchase refunds

Refunds use `Transaction.kind = "refund"`. They retain the incoming entry's
negative bank amount and posting date. Income statements treat them as signed
expense reductions, never income. A purchase of 1,000 followed by an 800 refund
therefore contributes 200 to spending. A linked refund reduces the purchase's month and category, not its banking
month; account balances keep the real booking date. An unlinked refund reduces
spending in its own month.

The optional `refund_of_id` links a refund to its original purchase. Several
refunds may reference one purchase. A combined refund can be split using the
existing transaction split workflow before linking each child to a purchase.
Linking copies and locks the purchase category when present; an uncategorized
purchase preserves the refund's category and its existing lock state. Linking
does not change either bank amount.
Sender names, amounts and currencies do not need to match. Purchase detail net
cost uses each refund's dated exchange rate and displays unavailable when a rate
cannot be obtained. It includes only refunds accessible to the viewer.

Preview users can mark, link and undo refunds from transaction details, or mark
a new income entry as a refund (optionally linking the purchase) while creating
it. On the new-transaction form the purchase picker lists the most recent
purchases; older purchases can be linked afterward from transaction details. The
existing preview preference gates these entry points; a request that
sets the refund flag without preview access is rejected rather than silently
saved as ordinary income. Already classified refunds remain correctly accounted
for when preview is turned off. Read-only and annotation-only account shares
cannot change classification.

Use `Transaction#mark_as_refund!(purchase: nil)` and `#clear_refund!` for manual
classification, preserving enrichment locks and provider metadata. Unpaired
credit-card payments may be corrected to refunds; undo restores their prior
kind. Undo remains a manual classification, protected from provider enrichment.
Auto-transfer matching and recurring-income identification exclude refunds.
Unlink before excluding a linked purchase, splitting linked transactions or creating transfers. Deleting a
purchase converts its linked refunds back to ordinary income; nothing keeps
reducing spending without a purchase.

Expense aggregates must preserve signs: do not wrap their sums in `ABS`, clip
refund-only categories to zero or move negative spending into income. Budget
visualization percentages can be zero while actual spending remains negative.
The bank-direction `Entry#classification` is retained for API compatibility;
financial reports and refund filters use the transaction kind.

The transaction search's expense and refund filters are separate row types.
Search totals describe the selected rows: select both to see net spending for
those rows. Reports convert each row at its dated rate, like other report rows;
linked purchase net cost uses each refund's dated rate.

Archive restoration skips absent and unchanged refund links. Explicit null still
clears a link when replaying a session. Missing purchase references leave refunds
unlinked in permissive imports; strict session imports reject missing references
to avoid silently losing archive relationships.

The nullable indexed self-reference is introduced by
`20261119120001_add_refund_of_to_transactions.rb`. Its index builds concurrently
outside a DDL transaction, and its foreign key is added without validating
existing rows. `20261119120002_validate_refund_of_foreign_key.rb` validates it
separately, avoiding a write-blocking table scan. The first migration can resume
after interruption, including rebuilding an invalid concurrent index. Previews
that already applied the original migration keep their existing reference and
validated foreign key. Rollback removes refund links, so export them first if
they must be retained. No historical transactions are automatically reclassified.
Migration and runtime verification follow the
[development guide](development.md).

## API and assistant

API transaction responses retain the legacy cash-direction `classification` and
`signed_amount_cents` fields. An incoming refund remains `classification: income`
and has positive cash-flow minor units; `kind: refund`, `refund: true`, and
`reporting_classification: expense` identify its expense-reduction meaning.
`type=refund` selects refunds; `type=income` excludes them and `type=expense`
excludes them (refunds are a separate `type=refund`); web and API now agree.

Create or update with `refund: true` and optionally `refund_of_transaction_id`
(a transaction ID, not an entry ID). Updating an existing refund with a purchase
ID relinks it; explicit null unlinks it; omission preserves the link.
`refund: false` removes classification and the link. Flags must be JSON booleans.
Writes require a write API key and a writable account; purchases must be
accessible. Refund-only updates may classify split children, but cannot edit
their financial fields. Invalid writes roll back the entire transaction.

`refund_transaction_ids` and `refund_of_transaction_id` reveal only accessible
links. `net_purchase_cost` contains signed decimal `amount`, minor-unit
`amount_cents`, and `currency`, using only accessible linked refunds and their
dated exchange rates. `net_purchase_cost_status` is `available`, `not_applicable`,
or `exchange_rate_missing`; missing rates return null rather than a guessed cost.
A cost based on visible refunds is not a claim about inaccessible accounts.

The assistant transaction tool returns the same metadata, labels refunds with
`classification: refund`, supports a refund filter, and exposes `total_refunds`
separately from income. API refund classification is available independently of
the UI preview preference; account permissions still apply.
