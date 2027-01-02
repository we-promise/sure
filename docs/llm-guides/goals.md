# Working with the Goals feature

Reference for changes to the savings-goals feature. Covers the data
model, the surfaces that consume it, the load-bearing invariants, and
the gotchas worth knowing before you touch the code.

## Architecture overview

```text
GoalsController#index
  → @active_goals = Family.goals.includes(:open_pledges, linked_accounts: :account_providers)
  → KPI strip + per-goal cards (Goals::CardComponent)
  → pending-pledges callout if any goal has an open pledge

GoalsController#show
  → @goal.open_pledges.reverse_chronological → pending-pledge banners
  → progress ring (Goals::ProgressRingComponent)
  → projection chart (data-controller="goal-projection-chart")
  → Goals::FundingAccountsBreakdownComponent (linked-account rows)
  → Notes section if @goal.notes.present?

GoalPledgesController#create (turbo-frame: modal)
  → goal.goal_pledges.new(amount:, account:, kind: kind_for_account(account))
  → save! → matches?-loop runs once the next sync arrives

Account::ProviderImportAdapter#import_transaction
  → GoalPledge::Reconciler.new(entry).run  (transfer-kind path)
Account::ReconciliationManager#reconcile
  → GoalPledge::Reconciler.new(prepared_valuation).run  (manual_save path)

In-app transfer deposits (transfer-kind path, after the caller's transaction
commits, via GoalPledge::Reconciler.run_after_commit):
Transfer::Creator#create                           → inflow leg
TransferMatchesController#create                   → inflow leg
Rule::ActionExecutor::SetAsTransferOrPayment       → inflow leg (goal-linked accounts only)
Trade::CreateForm (unlinked cash deposit)          → the deposit entry

SweepExpiredGoalPledgesJob (cron, every 15 minutes)
  → GoalPledge.open_and_expired_now.find_each(&:expire!)
```

## Key files

Model layer:

- `app/models/goal.rb` — balance, pace, status, projection, color map.
- `app/models/goal_pledge.rb` — pledge, match policy, lifecycle.
- `app/models/goal_pledge/reconciler.rb` — entry-to-pledge resolver, called from the import adapters and, through `run_after_commit`, from in-app transfer deposits.
- `app/models/account.rb` — `#manual?` instance method (mirrors the `Account.manual` scope) drives pledge kind detection.
- `app/models/family.rb` — `#savings_inflow_velocity` powers the KPI strip.

Controllers / routes:

- `app/controllers/goals_controller.rb` — index / show / new / create / edit / update / destroy (any state) / pause / resume / complete / archive / unarchive.
- `app/controllers/goal_pledges_controller.rb` — new / create / renew / destroy.
- `config/routes.rb` — `resources :goals do resources :pledges ... member { patch :renew } end`.

Views:

- `app/views/goals/index.html.erb`, `show.html.erb`, `new.html.erb`, `edit.html.erb`.
- `app/views/goals/_form_stepper.html.erb`, `_form_edit.html.erb`, `_pending_pledge_banner.html.erb`, `_empty_state.html.erb`, `_color_picker.html.erb`.
- `app/views/goal_pledges/new.html.erb`.

View components:

- `app/components/goals/card_component.{rb,html.erb}` — goal card on the index.
- `app/components/goals/funding_accounts_breakdown_component.{rb,html.erb}` — per-account widget on show.
- `app/components/goals/avatar_component.{rb,html.erb}` — colored letter/icon avatar.
- `app/components/goals/account_stack_component.{rb,html.erb}` — overlapping account avatars on the card.
- `app/components/goals/progress_ring_component.{rb,html.erb}` — show-page ring.
- `app/components/goals/status_pill_component.{rb,html.erb}` — status chip.

Stimulus controllers:

- `app/javascript/controllers/goal_stepper_controller.js` — two-step create modal.
- `app/javascript/controllers/goal_pledge_preview_controller.js` — live amount-impact preview + helper-text toggle.
- `app/javascript/controllers/goal_projection_chart_controller.js` — D3 projection chart on show.
- `app/javascript/controllers/goals_filter_controller.js` — index filter chips + search, with URL state.

Schema / migrations:

- `db/migrate/20260514120000_create_goal_pledges.rb` — table + enums + partial indexes + amount check.
- `db/migrate/20260514120001_drop_goal_contributions.rb` — old ledger.
- `db/migrate/20260514120002_add_pledge_id_index_to_transactions.rb` — partial unique on `transactions.extra->'goal'->>'pledge_id'`.

Tests / fixtures:

- `test/models/goal_test.rb`, `goal_pledge_test.rb`, `goal_pledge/reconciler_test.rb`.
- `test/controllers/goals_controller_test.rb`, `goal_pledges_controller_test.rb`.
- `test/jobs/sweep_expired_goal_pledges_job_test.rb`.
- `test/fixtures/goals.yml`, `goal_accounts.yml`, `goal_pledges.yml`.

Locales:

- `config/locales/views/goals/en.yml`, `goal_pledges/en.yml`.
- `config/locales/models/goal/en.yml`, `goal_pledge/en.yml`.

## Data model

A goal records a name, optional target amount, optional target date, color, optional
icon, optional notes, currency, and an AASM `state` (`active` / `paused` /
`completed` / `archived`). It links cash, investment and crypto accounts via the
join table `goal_accounts`.

The goal's *progress* is computed live from its linked accounts. There is
no ledger of contributions. `Goal#current_balance` sums, over the linked
accounts, this goal's share of each one: its earmark
(`goal_accounts.allocated_amount`, scaled down pro rata when the earmarks
on an account exceed its figure), or for an unallocated link the remainder
after other goals' earmarks (`Goal#backing_share_for`). The share is taken
in the account's native currency, preserving shared-pool limits, and then
converted to the goal's currency at request time.

An earmark is either typed in or filled by a tag. With
`goal_accounts.fill_tag_id` set, `Goal::TagFill` reads the earmark live: the
deposits on that account carrying the tag, minus the expenses there carrying it.
Those expenses count as consumed (`Goal#total_consumed_amount`), so `consume!`
is refused on such a link. Nothing is stored when a transaction is tagged, edited
or deleted, so there is no callback to keep in step. Excluded, pending and
future entries and split parents do not count. A tagged refund, or a transfer
tagged on both sides between two accounts of the goal, counts as a new deposit.
Such a link stores `allocated_amount` 0, never NULL: NULL is a whole-account
claim. Read earmarks through `Goal.pooled_allocations_for` or
`Account#goal_earmarked_total`, not the raw column. Deleting the tag keeps the
amount reached as a typed earmark and adds what was spent to `consumed_amount`,
as completing the goal does; replacing it moves the link to the new tag.
One tag fills at most one unreleased goal per account, or both would count the
same deposits: writing the link, restoring the goal and replacing the tag all
check it through `Goal#tag_fill_conflict_on`. A deposit carrying two tags that
fill two goals does count in full for each, so the account's free amount is
understated by it; that is left to whoever tags the deposit.
A transaction without an exchange rate is left out and reported, so anything that
makes the amount final (deleting the tag, completing the goal) is refused until
the rate is available.

The target is optional for one-off goals: without one, the goal only sets
money aside. `Goal#targeted?` is the test. Such a goal has no target date, no
remaining amount and no projection, and stays out of the plan card's progress
bar. A `maintained` reserve always needs a target.

`progress_basis` says what each account's figure counts before that share
is taken, and the user chooses it on the form: `balance` (the default) is
the account's balance, what it is worth today; `contributions` is the
balance minus the account's cumulative market gain or loss (the sum of
its signed `balances.net_market_flows`, so a loss adds back), floored at
zero. Nothing re-bases a goal on save or when an account is linked, so an
explicit choice is kept (#3964).
`market_value_money` separately shows the backing's current market value,
whatever the basis.

A goal that has completed reports `completed_amount`, frozen on the basis
it had when it closed, instead of the live figure; its basis is locked
until it is reopened or restored. An archived goal that never completed has no
snapshot and keeps the live calculation.

Market gains come from `balances.net_market_flows`, which is derived from
holdings, so an account synced as a bare balance with no holdings (common for
crypto wallets) has none: its contribution progress equals its balance and
price moves still show up.

A `GoalPledge` is an intent: amount, account, kind, status, expires_at.
The status enum is `open` / `matched` / `cancelled` / `expired`. The kind
enum is `transfer` / `manual_save`; kind is decided at create time by
`Account#default_pledge_kind` (see "Connected vs manual accounts").

## Currencies and account allocations

A goal can link cash, investment and crypto accounts in different currencies.
New goals use the family's display currency, matching the target field; an
existing goal's currency remains locked. Target, progress, consumed amount and pledges use goal
currency. Each `GoalAccount#allocated_amount` remains in its account's currency.
Shared-pool allocation and pro-rata scaling happen before conversion, so goals
with different currencies cannot double-count the same account.

`Goal::CurrencyConverter` uses `ExchangeRate.find_or_fetch_rate` through `Money`,
with a request-scoped rate cache shared by prepared goals. Current backing, pace
and funding inflows use today's rate (pace is an estimate, and a rate per entry
date would reach the provider on every render); consumption and pledge matches
use the entry date. Tag fills convert each transaction as the account's balance
does: at the rate stored on the transaction, else the one of its date. Budget
cash reservations convert native earmarks directly to budget currency rather
than going through an intermediate goal currency. Consumption converts the
entered goal-currency amount back into native units before releasing an earmark.

Unavailable rates never become 1:1 conversions. Read surfaces show the known
subtotal and a missing-rate warning (`Goal#currency_conversion_incomplete?`
runs the backing, pace and market-value conversions first, so the warning can
render above them); writes that require conversion are refused, including a
spend from a whole-account link while a sibling's tagged deposit has no rate,
and pledge matches wait for a rate. Goal history charts opt into strict currency
conversion and omit the saved line when it cannot be converted. Existing stored
balances and transactions are unchanged; no migration is required.

## Status semantics

`Goal#status` is computed at render time:

- `:no_target` when the goal has no target amount.
- `:reached` when `progress_percent >= 100`.
- `:no_target_date` when `target_date.nil?`.
- `:pace_unknown` when the goal has a deadline but `pace_measurable?` is
  false: at least one linked account gives no evidence of how its balance
  moves (see below). It is neither on track nor behind, so it stays out of
  the "behind" count and the on-track tile's denominator (whose subline
  counts it instead), sorts beside `:no_target_date`, and has no index chip
  of its own.
- `:on_track` when the goal has a deadline and `monthly_target_amount <= pace`.
- `:behind` otherwise.

The AASM `state` is independent. Read `Goal#display_status` (not `#status`)
to get the right pill label: it returns the AASM state when it's not
`:active`, otherwise falls through to `#status`.

`archived` is a "keep it as a record" state, **not** a prerequisite for
deleting. `GoalsController#destroy` accepts a goal in any state. The only
affordance is the kebab on the show page — index cards deliberately carry
no actions, so the card stays a single click target. A delete cascades
only to `goal_accounts` and `goal_pledges`;
`GoalPledge#clear_matched_transaction_extra` unstamps
`extra["goal"]["pledge_id"]` from any transaction a matched pledge
claimed. No account, balance, entry or transaction is removed. Reuse
`Goal#deletion_confirm` rather than building a second `CustomConfirm` at
a new call site.

`Goal#pace` is the rolling 90-day net inflow into the linked accounts,
divided by three. The query joins `entries` with `transactions`
(valuations excluded by join shape), drops excluded entries, and drops
pending provider transactions via `Transaction.excluding_pending`. This
last filter matters: a pending Plaid deposit that later reverses would
otherwise quietly reshape pace.

That reads cash transactions only, so an account maintained by balance
updates (a manually tracked pension or superannuation fund) would always
show 0. Each linked account therefore takes exactly one of four paths, in
this order, unless its link is filled by a tag: then only the tagged deposits
of the same 90 days count (`Goal.tag_pace_for`), and none is a measured zero.

1. **Transactions.** At least one counted transaction in the 90-day
   window: the net inflow above, divided by three. Unchanged.
2. **Balance.** Otherwise, a `reconciliation` or `current_anchor` valuation
   in the trailing 365 days: the account's balance today minus the
   `end_balance` of its latest balance row on or before a year ago,
   divided by twelve. On the contributions basis the window's
   `net_market_flows` are subtracted, so pace measures what progress does.
   Stored balances include excluded entries, so excluded transactions in
   the window are taken back out, as path 1 leaves them out. They are read
   as `Balance::SyncCache` counts them: split parents skipped, amounts
   converted to the account's currency, unconvertible entries skipped.
   With no balance row a year back, the account is unmeasured; a missing
   row is never read as a zero opening balance.
3. **Dormant.** Otherwise, any transaction that is neither excluded nor
   pending, at any date: a measured zero.
   A savings account nobody has paid into lately is honestly behind.
4. **Unmeasured.** Anything else (an opening balance and nothing since,
   or valuations all older than a year).

`Goal#pace_measurable?` is true only when every linked account is on path
1, 2 or 3. `Goal#pace` stays numeric (an unmeasured account adds 0). When
pace is unmeasurable, `projection_payload` sends `avg_monthly: nil` and no
shortfall label, and the chart draws no projection line. The evidence is
read by `Goal.pace_for` and `Goal.balance_pace_for`, both family-wide and
injected by `Goal.inject_backing_math!`, so a page of goals costs no
query per goal. That method reads the linked account ids once
(`Goal.linked_account_ids_for`) and passes them to both, and to
`Goal.market_flows_for`.

`Goal#monthly_target_amount` is `(remaining_amount / months_remaining).ceil(2)`.
`months_remaining` uses day precision: `(target_date - Date.current) / 30.0`,
clamped at zero. Calendar-month math is wrong here — it produces a cliff
in the last 30 days where the required monthly rate spikes.

A goal may carry an `expected_annual_return` (a fraction, -0.5 to 0.5; blank
assumes none). With one, the balance compounds monthly at the rate / 12, over
the same 30-day months (without one, the projection stays a straight line over
30.44-day months, as the chart draws it):
`projection_end_amount`, the required monthly, the on-track date and the
chart's projection, required line and hover all read it. `required_monthly` is
the solved amount, negative when growth alone would overshoot; status and the
catch-up compare the pace with it. `monthly_target_amount` floors it at zero,
and every figure shown as "required" uses that; the projection panel states the
gap beside it from the catch-up. Blank or 0% keeps the
linear figures. `return_assumed?` decides where a return applies: a target
date, not a reserve, and the balance basis (on the contributions basis growth
is not progress). Where it applies, a balance-measured pace leaves market
movement out so growth is not counted twice. A return is refused when a
linked account is measured from its balance updates with no market flows to
take out (`balance_trend_includes_growth?`): its trend already holds its
growth. It is checked only where the return applies, and only when a save
changes the return, the target date, the basis or the links, so a goal whose
account has since become balance-measured can still be consumed or renamed.

`Goal#catch_up_delta_money` returns `max(0, required_monthly - pace -
sum_of_open_pledges)`. The show-page catch-up alert hides when this is
zero; the pledge CTA inside the alert pre-fills with this delta, so
accepting it once funds the gap rather than stacking the full required
rate on top.

## Pledge match window

`GoalPledge#matches?` checks three things:

1. The pledge is open.
2. The entry is on the pledge's `account_id`.
3. The entry's `date` sits in `[created_at - 5d, max(created_at + 5d, expires_at)]`,
   and the entry's `|amount|` is within `$0.50` or `1%` of the pledge
   amount, whichever is larger.

The upper-bound date widens when `extend!` pushes `expires_at` forward.
Without that widening, "Extend 7 days" would push the expiry forward but
the actual match window would stay anchored at creation.

The reconciler picks pledges by `(account_id, status: "open", kind:
expected_kind, expires_at >= NOW())`. `expected_kind` is `"manual_save"`
for valuation entries and `"transfer"` for transactions.

When a pledge resolves on a transaction, the reconciler stamps
`transaction.extra["goal"]["pledge_id"] = pledge.id` and sets
`pledge.matched_transaction_id`. Two partial unique indexes enforce
single-claim semantics:

- `goal_pledges (matched_transaction_id) WHERE matched_transaction_id IS NOT NULL`
- `transactions ((extra -> 'goal' ->> 'pledge_id')) WHERE (extra -> 'goal' ->> 'pledge_id') IS NOT NULL`

`Goal#last_matched_pledge_at` joins through `matched_transaction_id` to
the entry's `date`, so the show-page header reads the actual entry date,
not `goal_pledges.updated_at`. The distinction matters: a sync resync
would otherwise touch `updated_at` on every matched pledge and reset the
"Last pledge matched N days ago" copy across every goal.

## Connected vs manual accounts

`Account#manual?` returns true when the account has no
`account_providers` association rows, no `plaid_account_id`, and no
`simplefin_account_id`. This mirrors the `Account.manual` query scope.

`Account#default_pledge_kind` is per-account: manual cash accounts get
`manual_save`; connected accounts and every investment or crypto account
(`balance_type == :investment`, manual or not) get `transfer`, because a
positive valuation delta there is usually a market move, not a deposit. A
goal with one manual and one connected linked account works correctly; the
kind reflects the specific account the user picked, not the goal as a whole.

`Goal#pledge_action_label_key` picks the modal copy from the same method:
"I just transferred…" when any linked account uses `transfer`, "I just
saved…" otherwise.

## Color map

`Goal#account_color_map` returns `{ account_id => palette_hex }` for the
goal's linked accounts, sorted by id and assigned palette colors in
order. Three surfaces consume the map: `AccountStackComponent` on the
goal card, the distribution bar in the funding widget, and the avatars
in the funding widget rows. A given account renders the same color on
every surface within a goal.

Account avatars outside a goal context (the new-goal account checklist)
still call `Goals::AvatarComponent.color_for(account.name)`. The
mismatch is acceptable because the form is a one-shot picker, not a
recurring view.

## Common tasks

### Adding a new field to `Goal`

1. Migration: `add_column :goals, :your_field, :type`. Add a partial
   index if the field is queried.
2. Validation: add to `Goal` if presence/range rules apply.
3. Strong params: update `goal_params` and `goal_update_params` in
   `GoalsController`.
4. Form: surface in `app/views/goals/_form_stepper.html.erb` (create) and
   `_form_edit.html.erb` (edit).
5. Locales: add labels under `goals.form_stepper.step1.fields.*` and
   `activerecord.attributes.goal.*`.
6. Display: pick the right surface (header on show, secondary line on
   the card, etc).
7. Tests: extend `test/models/goal_test.rb` for validation; controller
   tests for the form-param flow.

### Adding a new status to `Goal#status`

The enum is implicit in the method body (symbol returns); adding a
state means touching:

1. `Goal#status` to return the new symbol from the right branch.
2. `Goal#display_status` if the new status interacts with the AASM
   states.
3. `Goals::StatusPillComponent::VARIANTS` to add the chip styling
   (classes + icon).
4. `Goals::CardComponent#footer_line` if the footer copy depends.
5. `GoalsController#kpi_payload` if the KPI strip counts it, and
   `tracked_total` if it has no pace benchmark.
6. `Goal::ACTIVE_DISPLAY_STATUS_RANK`, or it sorts below funded reserves.
7. `config/locales/views/goals/en.yml` under `goals.status.*` for the
   pill label, plus chip and subtitle keys if the new status filters
   on the index.
8. `Goal#status_callout_context` if the show page should explain it.
9. `Goals::StatusPillComponent#status_key` and the goal-filter Stimulus
   controller (`data-status="..."` on chips) if the new status filters.

### Adding a new pledge kind

The kind is a Postgres enum (`goal_pledge_kind`) backing the
`GoalPledge#kind` attribute. Adding a new value:

1. Migration: `ALTER TYPE goal_pledge_kind ADD VALUE 'your_kind'`.
   This is irreversible in Postgres; consider whether you really need a
   new kind versus a different match strategy on an existing one.
2. `GoalPledge::KINDS` constant.
3. `GoalPledgesController#kind_for_account` if the new kind has a
   per-account trigger.
4. `GoalPledge::Reconciler#expected_kind` if the new kind matches a
   different entry shape.
5. Locale + modal helper text in `goal_pledges.new.helper_*`.

### Touching the reconciler

The reconciler is hot — every imported transaction across every provider
calls it. Things to watch:

- The outer `rescue StandardError` is protective: an unexpected raise
  here would break the importer for every account. Keep the rescue, but
  forward to Sentry so the underlying bug stays visible.
- The inner rescue catches `NotOpenError`, `RecordInvalid`, and
  `RecordNotUnique`. These cover the known race conditions (another
  worker claimed the pledge first; another pledge claimed the
  transaction first). Adding new exception classes here should be a
  deliberate decision.
- The `find_each` loop returns from the method on first successful
  resolve. On a rescued failure it falls through to the next candidate
  pledge.

## Gotchas

Accounts can fund multiple goals using fixed native-currency allocations.
Whole-account links are exclusive while their goal remains active or paused;
completed and archived goals release their reservation.

`Goal#pace` includes paychecks, rent, debit-card spend — anything on
the linked account. For a goal linked to primary checking, the metric
matches "net change in balance," not "intentional savings." A user
living paycheck-to-paycheck shows near-zero pace even when they
consciously transfer money in. Isolating intentional savings would need
transfer-pair detection.

Status transitions on a single sub-pace month. The current behaviour is
honest but jarring; a two-month moving condition or a recovery banner
would soften the "great for five months, vacation in June, suddenly
Behind" case.

Light-mode contrast on pale palette entries is weak against
`bg-container`. The fix lives in the design system, not in the goal
feature. The distribution bar segments and the goal-card ring are the
visible surfaces.

`Goal#balance_series_values` rescues `StandardError` and logs to Sentry
when `Balance::ChartSeriesBuilder` raises. The chart degrades to
target-line-only rather than 500ing. If you're debugging "why is the
projection saved-line empty," check Sentry first.

## Demo data

`Demo::Generator#generate_goals!` seeds eleven goals chosen to surface
every state on at least one card:

- Active + computed status: `:reached`, `:on_track`, `:behind`,
  `:no_target_date`, `:no_target`, plus a past-due active goal that exercises the
  "was due" header copy.
- A goal filled by the tagged deposits of an account.
- AASM: paused, archived, completed.
- Two open pledges (banner + index callout).
- One matched pledge bound to a real recent inflow transaction
  (exercises the "Last pledge matched N days ago" header).

Routing goals to different account pools (primary checking holds
the bulk of the balance; secondary checking holds a tenth) is what
forces certain goals to land below their target instead of overshooting.
If you change the demo's account balances, the goal targets need to
move too.

To regenerate from scratch:

```sh
bundle exec rails db:drop db:create db:schema:load
SKIP_CLEAR=1 bundle exec rake demo_data:default
```

`SKIP_CLEAR=0` clears existing data first; on a freshly-loaded schema
the clear step has known issues with the `trades` constraint so the
`SKIP_CLEAR=1` path is the reliable one.

## Background processes

`SweepExpiredGoalPledgesJob` runs every 15 minutes via sidekiq-cron
(`config/schedule.yml`). It scans `GoalPledge.open_and_expired_now` and
flips matching rows to `expired`.

`GoalPledge::Reconciler` runs synchronously inside the existing import
pipeline; it is not a separate job. Any provider sync (Plaid,
SimpleFIN, Lunchflow, Enable Banking, Brex, IBKR, Kraken, SnapTrade) and
any manual balance reconciliation feeds through `Account::ProviderImportAdapter`
or `Account::ReconciliationManager` and trips the reconciler hook.
