# Zakat integration: how it was added, how to check it

This document records how the zakat feature from the edited "Mizan" project was
added to an unmodified copy of Sure, what was deliberately left out, what is
waiting for approval, and how to verify it. The feature itself — rules,
sources, assumptions and unsupported cases — is described in
[`docs/zakat.md`](zakat.md).

## Ground rules

- **Base:** Sure `we-promise/sure` at commit
  `fc05655241c5e77784a5c0d7409d58169d0cde19` (tree
  `0ee564f7378d5206d332f7e35486b0b39618ae4c`). This is the commit the edited
  project was built on: its `HEAD` is this commit and all of its zakat work is
  uncommitted changes on top. The tree hash was checked against GitHub's API.
- **Additions only.** No file tracked at the base commit is changed, deleted,
  renamed or re-moded. This is checked by SHA-256 over all 9,005 original
  files plus `git diff --name-status <base> HEAD` (see "Integrity check").
- **No original Sure demo data is touched.** The edited project's
  `zakat:demo` task wrote accounts, a category and preferences into the
  original demo user, so it was not carried over. It is replaced by an
  isolated QA demo (`zakat:qa_demo`).

## Where each piece plugs in without editing Sure

| Need | Original file the edited project changed | How it is done here |
|---|---|---|
| Routes (`/zakat…`, `/api/v1/zakat…`) | `config/routes.rb` | `config/initializers/zakat.rb` uses Rails' public `Rails.application.routes.append`. None of the paths exist in `routes.rb`, so nothing is shadowed; appended routes survive route reloads. |
| `user.zakat_profile` and similar associations | `app/models/user.rb`, `account.rb`, `family.rb` | Not needed. Zakat code queries its own models (`ZakatProfile.find_by(user:)`, `ZakatPayment.where(user:)`). Deleting a user, account or family removes zakat rows through the database's `ON DELETE CASCADE` foreign keys. |
| Daily metal price cron | `config/schedule.yml` | Registered at Sidekiq server start with `Sidekiq::Cron::Job.create`, the same pattern Sure's `AutoSyncScheduler` and `MarketDataScheduler` use (`config/initializers/zakat.rb`). |
| API schemas for rswag | `spec/swagger_helper.rb` | Same schemas, in `spec/support/zakat_api_schemas.rb`, used inline by `spec/requests/api/v1/zakat_spec.rb`. |
| Arabic key-parity i18n test | `test/i18n_test.rb` | Dropped with the Arabic interface. |
| Glass stylesheet | new `zakat_glass.css` | Not carried over; pages use Sure's own components and tokens. |
| Sidebar "Zakat" item | `app/helpers/application_helper.rb`, `app/views/layouts/application.html.erb`, two locale files | **Waiting for approval** — no extension point exists (see below). |
| Assistant / MCP tools | `app/models/assistant.rb` | **Waiting for approval** — the tool list is a constant in an original file. |
| `db/schema.rb` | `db/schema.rb` | **Waiting for approval** — see "Schema". |
| Madhab choice inside sign-up | onboarding views/controller | **Waiting for approval** — done as a first-visit setup step instead (see "Profiles"). |

## Waiting for approval: original-file exceptions

Each is a small, reviewed change; nothing was applied. Patches that apply
cleanly to the base commit are in `docs/zakat_integration/proposed/`.

1. **Sidebar item** — `proposed/01-sidebar-nav-item.patch`: adds
   `zakat_nav_item` (preview-gated, desktop-only, like Plan and Portfolio) to
   `ApplicationHelper`, one line in the layout's nav array, and the
   `nav.zakat` / `breadcrumbs.zakat` strings. Without it, Zakat is reached at
   `/zakat` (bookmark or typed URL); every page links to the others.
2. **Assistant and MCP tools** — `proposed/02-assistant-mcp-tools.patch`: adds
   `GetZakat`, `ExplainZakatRule`, `CompareZakatMadhabs`, `SimulateZakat` to
   `Assistant::PREVIEW_FUNCTION_CLASSES` and lists them in
   `docs/hosting/mcp.md`. The four classes are present and tested directly.
3. **`db/schema.rb`** — the two zakat migrations change the schema dump.
   Committing the regenerated `db/schema.rb` is needed for a plain
   `bin/rails db:schema:load` / CI test-database setup to include the zakat
   tables. Under the additions-only rule it is not committed; the generated
   dump is shown in `docs/zakat_integration/proposed/03-schema.rb.diff`. Until
   approved, prepare databases with migrations (commands below).
4. **Madhab step during sign-up** — a field on
   `app/views/onboardings/preferences.html.erb` saved by the preferences
   update. Instead, a new user's first visit to Zakat opens the setup step
   (see "Profiles").

## Profiles: defaults, setup and changes

- One `zakat_profiles` row per user (unique index). Family roles, accounts and
  `users` rows are never modified.
- **Existing users:** the migration `20261205090000_add_zakat_profile_defaults`
  gives every user that exists when it runs a Contemporary profile with
  `madhab_source = existing_user_default`. The migration run itself is the
  launch boundary — no guessed date. `ON CONFLICT DO NOTHING` keeps any
  existing profile, so an explicit choice is never overwritten, and running
  `ZakatProfile.backfill_existing_users!` again changes nothing. Such users go
  straight to the overview, which notes "Default profile — choose your madhab
  in Settings".
- **New users** (created after the migration) have no profile. Their first
  visit to `/zakat` opens the setup step with all five schools and a short
  English description of each. Saving records `madhab_source = explicit`.
  "Skip for now" saves Contemporary as `skipped_default`, which is not treated
  as a choice.
- **Changing later:** Zakat Settings, any time. Picking a school (there or
  "Use this madhab" on the lens) is explicit. Changing school keeps rule
  overrides; clearing them is a separate button with a confirmation.
- **Preview gate:** all zakat pages, settings and the API still require
  preview features, exactly as before. Nothing turns preview on for anyone
  (the QA demo users have it on).

## Changes to the edited project's code

- Associations replaced by explicit queries (see table above).
- Arabic interface removed: `?lang=ar`, the language switch, RTL layout and
  chart mirroring, `ar.yml`, Arabic Hijri month names. Rule and profile labels
  are always English. The Arabic wording inside `config/zakat/rules.yml` and
  `profiles.yml` is kept as unrendered reference data (the API catalog still
  returns it), so the rulebook's source tests are unchanged.
- Decoration removed: glass stylesheet, aurora, tilt, rotating coin, gauge,
  count-up animation and the four Stimulus controllers behind them. Pages are
  rebuilt with `DS::Card`, `DS::SegmentedControl`, `DS::Pill`,
  `DS::ProgressRing`, `DS::Button`, `DS::Link` and design-token classes.
- **Engine fix:** `Zakat::DailyBalances` filled a day with no earlier exchange
  rate from the earliest later rate with no upper bound, so assessing a past
  date could use a rate published after it. It is now bounded by the
  assessment date; the account is left out with a `missing_rate` warning
  instead. Regression test: `CalculationMatrixTest` "a rate dated after the
  assessment date is never used".

## Schema

Migrations add only new tables, indexes, constraints and one enum:
`zakat_profiles`, `zakat_account_settings`, `zakat_metal_prices`,
`zakat_snapshots`, `zakat_payments`, `zakat_harvests`,
`zakat_livestock_herds`, enum `zakat_recipient_category`. Every foreign key to
a Sure table cascades on delete (category/tag markers nullify). No original
table or column is altered.

## QA demo

```sh
ZAKAT_QA_PASSWORD='choose-a-local-password' bin/rails zakat:qa_demo
```

Refuses to run in production. Idempotent. Creates two families named
`[Zakat QA] Family A/B` and four users on `example.test`. Gold is priced at
100/g and silver at 1/g from 2024-01-01 (family-specific manual prices, so no
shared market data is written). Balances start on 2025-06-01. Open each page
with `?as_of=2026-12-01`.

| User | Madhab | Records | Expected on 2026-12-01 | Why |
|---|---|---|---|---|
| `zakat-qa-main@example.test` | Contemporary | 10,000 cash; 100 paid on 2026-06-10; 1,000 kg rain-fed wheat; 45 grazing sheep | Due **250**, paid 100, outstanding **150**; wheat 100 kg; sheep 1 | Above the 8,500 gold nisab for a full lunar hawl; 2.5%; payment applied to the due year |
| `zakat-qa-partner@example.test` | Maliki | 4,999.99 cash | **Below nisab**, nothing due | Under the 8,500 gold nisab |
| `zakat-qa-debts@example.test` | Hanafi | 10,000 cash; card owing 2,000; owns a 20,000 joint account, declares 50% | Zakatable **18,000**, due **450** | Hanafi deducts debts; nisab is the lower (silver 612.36) |
| `zakat-qa-shared@example.test` | Contemporary | Sees the joint account (shared, in finances), declares 50% | Zakatable **10,000**, due **250** | Ownership share; the account is not counted twice |

The original Sure demo is untouched: same user (`config/demo.yml`), same seed.

## Verifying

```sh
# databases (until db/schema.rb is approved, migrate instead of loading schema)
bin/rails db:create db:schema:load db:migrate
RAILS_ENV=test bin/rails db:create db:schema:load db:migrate
git checkout -- db/schema.rb    # keep the original schema dump byte-identical

bin/rails test test/models/zakat test/models/zakat_profile_defaults_test.rb \
  test/controllers/zakat_controller_test.rb test/controllers/zakat \
  test/controllers/api/v1/zakat_controller_test.rb \
  test/models/assistant/function/zakat_tools_test.rb test/lib/tasks/zakat_qa_demo_test.rb
bundle exec rspec spec/requests/api/v1/zakat_spec.rb
```

Results of the runs made for this integration are in the final report.
