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
- Of a split, only the parts can be refunds (`Transaction#refund_is_not_split`):
  they are what reports count. A part switches between a plain transaction and
  a refund by hand, and keeps its mark when the split is edited
  (`Entry#splits_keeping_refund_kinds`).
- A linked refund's category is never replaced by a sync, rule or categorizer
  (`ignored_enrichable_attributes`).
- A rule that sets transfers skips every refund.
- One refund links to one purchase; a purchase can have many refunds. A credit
  that covers several purchases is split first, and each part is linked.
- Both sides belong to the same family; they may be in different accounts and
  currencies.
- The refund is money coming in (negative entry amount) and the purchase money
  going out (positive). Neither may be a transfer leg, a split parent, pending
  or excluded. A transfer suggestion nobody acted on
  (`Transfer#untouched_suggestion?`) is not a transfer yet: it doesn't block,
  and linking or marking the money as a refund removes it. A split part can be
  linked on either side.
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
- A confirmed link copies the purchase's category to the refund, even over a
  locked one (see Category below): `Refund.link!` when it creates one,
  `#confirm!` when a suggestion is confirmed. Creating a pending suggestion
  copies nothing.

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
- The cap is checked only for a user who can see every refund of the purchase
  (`Refund.accounts_visible?`). Anyone else is refused a refund in the
  purchase's currency whatever its size (`:has_hidden_refund`), since an answer
  that depended on what is left would reveal the hidden amount.
- Deleting either transaction deletes the link (`dependent: :destroy`, and
  `on_delete: :cascade` on both foreign keys); the other side stands alone.

## Accounting

A refund is never income. Reports apply one rule, with one fallback:

- **A link the report covers.** The purchase counts at its amount less what
  its confirmed refunds gave back, each converted to the family currency at
  its own date, in the purchase's month, category, tags and account. The
  refund's own row is left out. Refunds that exceed the purchase take it
  below zero, so the excess is reported, not dropped.
- **Any other refund** (no link, or a side the report doesn't cover) counts on
  its own row as negative spending in its own category and month.

A group whose refunds exceed its spending shows the surplus as income in that
category, never as negative spending. Account balances are untouched. A
pending (suggested) link changes nothing, and an excluded, pending or
future-dated refund gives nothing back yet. An excluded purchase takes its
linked refunds out of reports with it.

A report covers a link when it covers both accounts: the member can see them,
they are included in reports and not tax-advantaged, and, for household
insights, both are shared. So a refund in an account someone can't see never
changes what they see.

- `Refund.counted_links_sql` is the one definition of a link a report counts.
  `Refund.given_back_sql` (the purchase's side) and
  `Refund.counted_through_purchase_sql` (the refund's side) are built on it,
  and take the report's account rule as `covered:`. Don't write this join
  anywhere else.
- `IncomeStatement::ScopedTransactionsQuery` applies it to every income
  statement query: `classification_sql` makes the refund kind an expense,
  `converted_amount_sql` nets the purchase,
  `refund_through_purchase_excluded_sql` drops the refund row and
  `netted_classification_sql` moves a group's surplus to income. `Totals`,
  `FamilyStats`, `CategoryStats` and `DailyExpenseTotals` use them, so
  budgets, the dashboard, both Sankeys and insights follow. A new query over
  income or expenses must use them too.
- An account filter narrows the link rule too: `IncomeStatement#totals_for`,
  `#monthly_income_expense_totals` and `#reportable_currencies` pass their
  `account_ids` on as the covered accounts. `FamilyStats` and `CategoryStats`
  count accounts of any status, so the other side of a link is held to the
  same rule (`linked_account_status_sql`).
- The Reports page builds some breakdowns in Ruby, from the same definition:
  `Transaction.excluding_refunds_given_back` (which also drops a refund that
  is pending or dated after today) and `Refund.refunded_totals`
  with the report's accounts (`report_account_ids`), then
  `ReportsController#report_row_amount` and `#move_refund_surplus_to_income`.
- `IncomeStatement::Totals#currencies` includes the currencies of refunds that
  lower a purchase, so a check for missing rates sees a refund's currency.

## Category

A confirmed refund carries its purchase's category, the way a transfer's
inflow leg shows its outflow's. `Refund#copy_purchase_category` copies it on
link, over a locked category and including none, read afresh under the link's
lock. The purchase copies any later change to its confirmed refunds
(`Transaction::Refundable`). Before the purchase's own update it locks the
purchase and its refunds in id order, as `Refund.lock_legs` does, so the
copy can't wait in a cycle with a refund's edit; it then locks the links, so
a refund unlinked meanwhile is left alone. While
linked, `Transaction#category_set_on_refunded_purchase?` makes the category
read-only: `category_editable?` is false, the category endpoint, the
drawer's update, bulk edits and the API update leave it alone, and the list and drawer show the
purchase's category greyed with a note. A linked refund is never
Uncategorized: `Refund::NOT_CONFIRMED_REFUND_SQL` or
`excluding_confirmed_refunds` sits next to `UNCATEGORIZED_EXCLUDED_KINDS`
in the Uncategorized filter, `Entry.uncategorized_transactions`, the Bayes
and AI categorizers and the category rule action. After an unlink the
refund keeps the copy and is editable again. When the purchase's category changes from the
category menu or the drawer, `RefundsHelper#refund_category_streams` also
replaces its refunds' category cells, so a refund on the same page updates
without a reload.

## Marking and linking by hand

Marking incoming money as a refund and linking it to a purchase are behind
Preview features. Taking the mark off and unlinking are not, so both stay
removable after the preview is turned off.

- The drawer's "Refund" toggle sets the kind on a refund with no purchase,
  next to the one-time toggle it replaces (`RefundsHelper#transaction_kind_toggles`).
  A linked refund has no toggle: it is unlinked first, and stays a refund.
  In the list such a refund shows its own amount with the "Refund" label
  (`RefundsHelper#refund_row_links`), as does one whose purchase the user
  can't see.

- `RefundsController` is nested under the refund's entry
  (`/transactions/:transaction_id/refund`): `new` searches or, with
  `purchase_id`, previews the link with `Refund#summary`; `create` calls
  `Refund.link!`; `destroy` removes the link, and with `refund_id` only that
  link, so an Unlink pressed on a link replaced meanwhile does nothing. The
  user needs write access to both accounts.
- A refund larger than what's left on the chosen purchase (or larger only at
  the exchange rate) can be linked in part, so the search no longer blocks a
  smaller purchase. `Refund#fitting_amount` is what fits, in the refund's
  currency, scaled by the same refund-to-purchase rate the cap uses and
  rounded down to what `entries.amount` keeps. `Refund.link_fitting_part!` splits that part off
  (`Entry#split_off_refund_part`, keeping name, category, merchant, tags,
  notes and reconciled status) under the same locks and links it. It refuses when another part fits
  by now than the one shown, and marks the original as a refund too, so a later
  edit of the split keeps the marks. The rest is a refund of its own
  with no purchase until it is linked to another, which is how one refund
  covers several purchases: the dialog carries on with the rest (the "Link $X"
  button submits into the dialog's frame and `RefundsController` redirects to
  the rest's search), and a dialog for a split part refreshes the page when
  it closes. A rest that is itself a split part gets a sibling
  part instead of a nested split. The offer needs the user to see the
  purchase's other refunds, since the figure would reveal their total.
- `Refund::PurchaseSearch` lists outflows on or before the refund's date in
  accounts the user can write to, through `Transaction::Search`. A query
  matches the name, notes, merchant or a tag's name, and rows show their tags,
  so a tag such as "Party" finds the purchases guests later pay back. With no query,
  likely matches (same merchant, or the same name after
  `Transaction::LabelNormalizer`, with at least the refund left on it) come
  first, and only purchases that can take the refund are suggested. A search
  also finds the ones that can't (transfers, split parents, ones with nothing
  left under the cap, ...), shown with the reason rather than hidden.
  A refund in an account the user can't see is left out of the ranking and the
  labels; the link itself is then refused.
  Each row shows its net cost and "Partly/Fully refunded" label as the list
  does (`RefundsHelper#refund_row_label`, so only to a user who can see the
  refunds).
- `RefundsHelper` holds the drawer and list logic: the link offer, the refund
  section on either side, the exclude note, the delete confirmation and the
  list row's label. The transactions list and an account's activity load the
  page's confirmed links with both sides (`Refund.for_page`), so the rows
  don't query one by one. A refunded purchase's row shows its net cost and a
  refund's row zero, each with its own amount struck through under the label
  (`RefundsHelper#entry_list_amount`, which the day totals sum too), and each
  row's tooltip names the other side. The row's cache key carries what the
  label shows (`refund_row_cache_key`), so an edit on the other side, a rate
  that arrives or a share that changes redraws it. A drawer edit also
  replaces the other side's rows and the drawer's refund section. The compact
  list shows no refund label: its rows and day totals use each entry's own
  amount, and a drawer edit leaves the other side's compact row alone.
- A link shows only to a user who can see both accounts. To anyone else each
  side shows as if unlinked, as in their reports, so nothing from the other
  account's transaction reaches them, its amount included. That covers the
  exclude note, the delete confirmation and the category streams after a
  purchase's category changes (whose targets name the refund).
- The link views share `refunds/_entry_row` (name, date and account, amount),
  `refunds/_amount_label` (the receipt label with a struck amount) and
  `RefundsHelper#refund_entry_details`.
- The net cost the list, drawer and confirm step show counts only refunds
  that give money back now (`Refund#gives_back?`: not excluded, posted, dated
  by today), as reports do; `Transaction#net_cost` takes the links to count.
  The confirm step's preview leaves the net cost as is for a refund that
  gives nothing back yet.
  The refund cap still counts every confirmed refund
  (`refundable_remaining`). When refunds in another currency come to more
  than the purchase, the drawer and the confirm step say so.
- The category picker offers "Match refund to purchase" on the same terms as
  the drawer (`offer_refund_link?`).

## Suggestions

`Family::AutoRefundMatchable#auto_match_refunds!` runs after transfer matching
in `Family::Syncer` and `Account::Syncer`, only when the family turns on
`refund_suggestions_enabled` (admin setting on the Auto Matches page, Preview
features; off by default). That page (`AutoMatchesController`) also lists the
open suggestions in a tab beside the transfers, each with "Review", which
opens the refund dialog, a check mark that links it at once if it still holds
at the amount shown (`Refund.link!`'s `suggested_amount`), and "Not a
refund"; there is no bulk confirm. Turning it on queues `AutoMatchRefundsJob`
to look through the last `LOOKBACK` (365 days); turning it off removes the
open suggestions and keeps confirmed links.

- A suggestion is a **pending** `Refund`: it changes no report, list figure or
  category until the user links it or turns it down (`Refund#reject!`, which
  stores a `RejectedRefund` so the pair never comes back).
- Its refund's list row shows a "Refund?" pill
  (`transactions/_refund_suggestion_match`, classic and compact) whose tooltip
  names the purchase. The pill, and the drawer's link button, open the refund
  dialog at the suggested purchase, so the user sees both sides before
  linking; the list row has no check mark for that reason. The dialog and the
  row both offer "Not a refund" (`RefundSuggestionsController`). A row with
  the pill isn't fragment-cached. Like unlinking, answering isn't behind
  Preview features, nor is linking the rest of a refund already linked in part
  (`Entry#rest_of_linked_refund?`).
- A pair needs the same amount and currency, the purchase dated up to the
  lookback before the refund, and the same merchant or, within one account,
  the same name after `Transaction::LabelNormalizer`. Across two accounts a
  name never counts: banks label both sides of a transfer alike, in any
  language. It must be unique both ways: an inflow with
  two such purchases, or a purchase two inflows could refund, gets none.
  Neither side may be a transfer (or a transfer suggestion with notes or a
  fee), split parent, excluded or pending, and one
  member must be able to write to both accounts, so someone can answer it.
- Each run holds the open suggestions to the same rules (`valid_refund_pairs`)
  and drops those that wouldn't be made today, also when a second purchase or
  refund has made one ambiguous, or that the link's rules would now refuse
  (`Refund#confirmable?`); linking a purchase by hand drops at once the
  suggestions it leaves no room for. A new pair is checked the same way again
  once its rows are locked. A sync from a date only suggests inflows from
  then, and one account's sync only pairs with a side in it, but rivals from
  before or in other accounts still make a pair ambiguous. A run while the
  setting is off removes what a run underway at the time left behind.
- Unlinking a confirmed refund also stores a `RejectedRefund`, so the pair
  isn't suggested again; unlinking while splitting stores one for each new part too.
- **A suggestion blocks nothing the user does.** `Transaction#refund_linked?`
  counts confirmed links only. Splitting either side, matching either side as
  a transfer by hand, or linking the refund by hand removes the suggestion
  (`Transaction#drop_refund_suggestions!`, `Transfer#drop_refund_suggestions`,
  `Refund.link!`).
- **Refund or transfer: one suggestion per pair.** Transfer suggestions need
  two accounts, the same amount and dates within 4 days; they compare no
  names. So the two only overlap for a pair in two accounts, a few days
  apart, with the same merchant, and there the refund suggestion
  knows more and wins:
  - it replaces a pending transfer suggestion nobody touched (no fee, no
    notes, standard kinds; never a confirmed transfer), without recording a
    `RejectedTransfer`;
  - automatic transfer matching and the "Transfer?" hint skip a leg of any
    refund link, pending included, so the two don't swap between syncs. The
    dialog to match a transfer by hand still lists such a leg
    (`include_refund_suggestions`), and matching it removes the suggestion.
    `find_or_create_transfer!` checks again under the lock;
  - "Not a refund" runs transfer matching from the purchase's date, so the
    pair can come back as a transfer suggestion at once.
- The pill and the dialog's "Not a refund" show only to a user who can see the
  purchase and write to both accounts. Turning down a suggestion whose purchase
  the user can't see answers as if there were none.

## Neighbouring features

- `Transfer` refuses a refund-linked leg, on create and again on confirm, so a
  pending transfer suggestion can't take over a leg linked since. It takes
  `FOR KEY SHARE` on both legs first, which conflicts with `Refund.lock_legs`,
  so a transfer and a refund link can't both pass their checks. Auto transfer
  matching skips refunds and refund-linked legs (suggested ones too), and skips just the pair when
  a link lands mid-run. Matching a refund with no link as a transfer by hand
  is allowed: the transfer sets the kind. The "set as transfer" rule action
  leaves them alone without failing the run, also when a link lands after its
  check.
- `Transaction#splittable?` is false for either side of a link, so rules and
  the API never split one. The split dialog and the assistant
  (`Transaction#splittable_by_hand?`) can split a refunded purchase when the
  user can write to all its refunds' accounts: each refund gets a part or is unlinked
  (`Entry#split_refunded_once!`, the RefundedSplit concern). Unless every
  refund is unlinked, each part must be spending, and the cap and the part's own checks run again
  (`Refund#moving_to_part` skips only the refund side, so a link kept while
  its refund is excluded or pending still moves). Pending suggestions on the
  purchase are dropped. A linked refund is never split. The purchase, its
  parts and their refunds are locked together in id order before the split
  lock (`lock_split_refund_legs!`), after any transfers on them.
- Editing a split moves its parts' refunds back to the parent and then to the
  parts the caller names (`Entry#resplit_refunded!`); unsplitting from the
  dialog or the assistant moves them back to the parent (`unsplit!(keep_refunds: true)`), which
  skips the link checks and refuses only when the parent turns out to be
  income, which can't be a purchase. A part keeps its notes and whether it is
  excluded, which the dialog doesn't show (`splits_keeping_part_details`); an edit that
  names a part another edit has since replaced is refused. Both need write access
  to every refund's account, as linking and unlinking do, checked again under
  the locks (`Entry#split_refunds_writable?`); otherwise the split refuses as before. Other
  paths, deleting a split, and any split with a part that is itself a linked
  refund still refuse (`Entry::SplitPartRefundLinkedError`, a
  `SplitPartTransferredError`), since replacing the part would delete the link
  unasked.
- Recurring detection, a series' history, income sources and bill matching leave refunds out by
  their kind, linked or not (`Entry.excluding_refunds`): money coming back is
  not a payday. A split into nothing but refunds is left out too; a split with
  other parts stays in.
- The family export carries confirmed links (`Refund`) and turned-down pairs
  (`RejectedRefund`) in `all.ndjson`, not suggestions. The import restores a
  link without the link rules, since a stored link may no longer meet them, and
  skips one whose side is missing, a transfer, a split parent or has the wrong
  sign. The kind travels with the transaction, so that refund imports as a
  refund with no purchase; a file that marks money going out as a refund
  imports it as a standard transaction. The CSV files don't carry links.
- Creating, confirming or destroying a link touches both entries, because
  report caches key on `Family#entries_cache_version`.

## Transaction list

- `Transaction::Search#totals` (the list's summary box, the merchant page and
  the assistant's transaction totals) follows the reports, from the same
  definition (`Refund.given_back_sql`, `Refund.counted_through_purchase_sql`).
  A refund is never income. One linked to a purchase the totals cover is
  taken off that purchase; any other lowers the expense sum itself.
  `refund_money` and `refund_count` sum the refunds apart. Refunds beyond the
  listed spending show as income. The totals cover a link when both sides are
  in `refund_covered_account_ids`: visible to the user, not tax-advantaged,
  active when only active accounts are listed, reported by the budget in a
  budget's drill-down. `totaled_currencies` includes the deducted refunds'
  currencies, so a missing rate for one is reported.
- The type filter's `refund` type narrows to the refund kind, linked or not.
  Income still lists refunds, so the filter only narrows and nobody loses a
  row. The checkbox is behind Preview features. With only refunds listed, the
  summary's Income slot reads "Refunds" with what they gave back.

## API

- `/api/v1/transactions` rows carry `refund_of_transaction_id`,
  `refund_transaction_ids` and `net_cost_decimal`, only for sides the caller can
  see (`Refund::VisibleLinks`, loaded once per page). `kind` is `refund` on
  a refund, and `type=refund` lists them, linked or not.
- `PATCH /api/v1/transactions/:id` takes `transaction[refund]`: true marks
  incoming money as a refund with no purchase (Preview features), false takes
  the mark off, refused while a link exists.
- `POST` and `DELETE /api/v1/transactions/:id/refund`
  (`Api::V1::RefundsController`) link and unlink, by the dialog's rules: write
  access to both accounts, and Preview features for linking only. A purchase
  with a refund the caller can't see refuses every amount alike.
- The split endpoints still refuse a refunded purchase, and suggestions and
  linking only the part that fits aren't in the API.

## Assistant and MCP

- `get_transactions` rows carry `refund_of`, or `refunds` and `net_cost`, for
  sides the user can see, and `types` accepts `refund`.
- `get_refund_candidates` (the dialog's search, and the pending suggestions) and
  `link_refund` (whole, or the part that fits at the `fitting_amount` the user
  agreed to, with `dry_run`; a suggestion only at its `suggested_amount`) are preview tools;
  `unlink_refund`, which also turns down a suggestion, is always available.
- `split_transaction` takes each refund's part in `refund_transaction_ids`, or
  `unlink_refund_ids`, and refuses until every refund is placed.
  `unsplit_transaction` moves the refunds back. `update_transaction` refuses to
  change a linked refund's category, and takes `refund` to mark a refund with
  no purchase (Preview features) or take the mark off (refused while linked).
- Chat runs in a job without `Current.user`, where `Refund.accounts_visible?`
  and `Refund.accounts_writable?` allow everything. A tool that reaches those
  rules runs in `Assistant::Function#as_user`.

## Accepted limitations

Deliberate trade-offs, so a review need not raise them again:

- **Lock timing.** Every refund path locks transactions before entries, in id
  order. A rarer path that can still meet another in the opposite order (a
  bulk edit and a concurrent edit of the same link, both legs of one link
  flipping sign at once) ends in a Postgres deadlock: one side rolls back with
  nothing half-saved. We don't add lock passes for these.
- **Stale in-memory records.** The checks assume the edit paths load records
  fresh; a record held across another request's commit is not defended against.
- **Live updates.** A drawer edit redraws the edited row, the other side's row,
  the drawer's refund section and the category cells. Day totals and a row
  whose link a sign flip just removed refresh on the next load.
- **What a member who can't see the other side sees.** Nothing from the other
  transaction: no amount, name, account or date. A linked refund's read-only
  category still says it comes from its purchase, because hiding that would
  leave a locked field with no reason.
