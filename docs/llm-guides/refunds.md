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
  or excluded. A transfer suggestion nobody acted on
  (`Transfer#untouched_suggestion?`) is not a transfer yet: it doesn't block,
  and `Refund.link!` removes it. A split part can be linked on either side.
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

## Linking by hand

Linking is behind Preview features; unlinking is not, so a link stays
removable after the preview is turned off.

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
  (`Entry#split_off_refund_part`, keeping name, category, merchant, tags and
  notes) under the same locks and links it. The rest is a transaction of its
  own, income until it is linked to another purchase, which is how one refund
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
  A purchase with a refund in an account the user can't see is listed as if it
  had none; the link itself still checks the cap.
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
- `TransactionsController#update` saves with the `:user_edit` context, and the
  drawer shows a rejected edit's errors.

## Suggestions

`Family::AutoRefundMatchable#auto_match_refunds!` runs after transfer matching
in `Family::Syncer` and `Account::Syncer`, only when the family turns on
`refund_suggestions_enabled` (admin setting on the Auto Matches page, Preview
features; off by default). That page (`AutoMatchesController`) also lists the
open suggestions in a tab beside the transfers, each with "Review", which
opens the refund dialog, a check mark that links it at once, and "Not a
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
  purchase and write to both accounts.

## Neighbouring features

- `Transfer` refuses a refund-linked leg, on create and again on confirm, so a
  pending transfer suggestion can't take over a leg linked since. It takes
  `FOR KEY SHARE` on both legs first, which conflicts with `Refund.lock_legs`,
  so a transfer and a refund link can't both pass their checks. Auto transfer
  matching skips refund-linked legs (suggested ones too), and skips just the
  pair when a link lands mid-run. The "set as transfer" rule action leaves them alone without failing
  the run, also when a link lands after its check.
- `Transaction#splittable?` is false for either side of a link, so rules and
  the API never split one. The split dialog and the assistant
  (`Transaction#splittable_by_hand?`) can split a refunded purchase when the
  user can write to all its refunds' accounts: each refund gets a part or is unlinked
  (`Entry#split_refunded_once!`, the RefundedSplit concern). Every part must
  be spending, and the cap and the part's own checks run again
  (`Refund#moving_to_part` skips only the refund side, so a link kept while
  its refund is excluded or pending still moves). Pending suggestions on the
  purchase are dropped. A linked refund is never split. The purchase, its
  parts and their refunds are locked together in id order before the split
  lock (`lock_split_refund_legs!`), after any transfers on them.
- Editing a split moves its parts' refunds back to the parent and then to the
  parts the caller names (`Entry#resplit_refunded!`); unsplitting from the
  dialog or the assistant moves them back to the parent (`unsplit!(keep_refunds: true)`), which
  skips the link checks. Unsplitting then refuses when the refunds in the
  purchase's currency come to more than the purchase, which only a split with a
  negative part allows, or when the purchase turns out to be income (`refuse_refunds_above_amount!`). Both need write access
  to every refund's account, as linking and unlinking do, checked again under
  the locks (`Entry#split_refunds_writable?`); otherwise the split refuses as before. Other
  paths, deleting a split, and any split with a part that is itself a linked
  refund still refuse (`Entry::SplitPartRefundLinkedError`, a
  `SplitPartTransferredError`), since replacing the part would delete the link
  unasked.
- Recurring detection, income sources and bill matching leave confirmed refunds
  out (`NOT_CONFIRMED_REFUND_SQL`): money coming back is not a payday.
- The family export carries confirmed links (`Refund`) and turned-down pairs
  (`RejectedRefund`) in `all.ndjson`, not suggestions. The import restores a
  link without the link rules, since a stored link may no longer meet them, and
  skips one whose side is missing, a transfer, a split parent or has the wrong
  sign, so its refund imports as plain income. The CSV files don't carry links.
- Creating, confirming or destroying a link touches both entries, because
  report caches key on `Family#entries_cache_version`.

## Transaction list

- `Transaction::Search#totals` (the list's summary box, the merchant page and
  the assistant's transaction totals) adds up what the rows show. A purchase
  counts at its net cost: less what its confirmed refunds gave back
  (`refunded_join_sql`, the rules of `Refund#gives_back?`), never below zero.
  A linked refund adds to neither Income nor Expenses; `refund_money` and
  `refund_count` sum it apart. Both apply only when the other side is in an
  account the totals cover (`refund_covered_account_ids`: visible to the user,
  not tax-advantaged, active when only active accounts are listed, reported by
  the budget in a budget's drill-down); otherwise this side counts as it would
  unlinked, as in the reports. `totaled_currencies` includes the deducted
  refunds' currencies, so a missing rate for one is reported.
- The type filter's `refund` type narrows to linked refunds whose purchase the
  user can see (`Refund.linked_refund_sql`; `EntrySearch` on account pages
  passes `Current.user`'s accessible accounts). Income still lists them, so the
  filter only narrows and nobody loses a row. The checkbox is behind Preview
  features. With only refunds listed, the summary's Income slot reads
  "Refunds" with what they gave back.

## API

- `/api/v1/transactions` rows carry `refund_of_transaction_id`,
  `refund_transaction_ids` and `net_cost_decimal`, only for sides the caller can
  see (`Refund::VisibleLinks`, loaded once per page). `type=refund` lists linked
  refunds.
- `POST` and `DELETE /api/v1/transactions/:id/refund`
  (`Api::V1::RefundsController`) link and unlink, by the dialog's rules: write
  access to both accounts, and Preview features for linking only.
- The split endpoints still refuse a refunded purchase, and suggestions and
  linking only the part that fits aren't in the API.

## Assistant and MCP

- `get_transactions` rows carry `refund_of`, or `refunds` and `net_cost`, for
  sides the user can see, and `types` accepts `refund`.
- `get_refund_candidates` (the dialog's search, and the pending suggestions) and
  `link_refund` (whole or the part that fits, with `dry_run`) are preview tools;
  `unlink_refund`, which also turns down a suggestion, is always available.
- `split_transaction` takes each refund's part in `refund_transaction_ids`, or
  `unlink_refund_ids`, and refuses until every refund is placed.
  `unsplit_transaction` moves the refunds back. `update_transaction` refuses to
  change a linked refund's category.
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
