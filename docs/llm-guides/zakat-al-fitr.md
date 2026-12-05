# Working with Zakat al-Fitr

Reference for changes to the Zakat al-Fitr module: the boundaries with Zakat
al-Mal, the data model, the history-integrity rules, how amounts and statuses
are worked out, where rates come from, and the pages and tests. The approved
plan is [`hackathon/zakat-al-fitr-plan.md`](../../hackathon/zakat-al-fitr-plan.md);
this guide describes what is built.

## Module boundaries

- Everything else under Zakah (`ZakahController`, `Zakah::*`, the six-step page
  at `/zakah`, its settings, classifications, nisab, hawl and calendar) is
  **Zakat al-Mal**. Fitr reuses none of its logic and must not change it.
- The two share only:
  - the gate: [`ZakahFeatureGuardable`](../../app/controllers/concerns/zakah_feature_guardable.rb)
    (preview features, then the user's Zakah toggle), included by
    `ZakahHomeController` and `Fitr::BaseController`;
  - the nav entry: "Zakah" opens the selection screen at `/zakah/home`
    (`ZakahHomeController`), with one card for Zakat al-Mal (`/zakah`) and one
    for Zakat al-Fitr (`/zakah/fitr`);
  - the Umm al-Qura table, read-only, through `Fitr::EidDate` (below).
- Fitr data belongs to a **user**, not a family. Every lookup goes through
  `Current.user` (`Current.user.fitr_seasons.find(...)`), so another user's id
  is a 404.

## Data model

```text
users ─┬─ 1:1 ─ fitr_settings          region (ISO country), currency
       ├─ 1:N ─ fitr_people            name, relationship, active
       ├─ 1:N ─ fitr_rates             user-provided values per region and Hijri year
       └─ 1:N ─ fitr_seasons ─┬─ 1:N ─ fitr_season_people ── N:1 (nullable) ─ fitr_people
                              └─ 1:N ─ fitr_payments
Verified Islamweb references: config/fitr/references.yml (not a table)
```

- One migration, `db/migrate/20261205120000_create_fitr_tables.rb`, creates
  every table with check constraints that mirror the model validations
  (`Fitr::Validations`): positive and finite amounts, `kg`/`g` units, known
  region and currency codes, at least one of food or cash on a rate, exactly
  one of food or cash on a payment.
- `fitr_seasons` is unique on `[user_id, hijri_year]` and holds a **copy** of
  the applied rate (`FitrSeason::RATE_COPY`, plus `giving_method`, `origin`,
  `reference_key`, `unverified_confirmed_at`) and `eid_expected_on`,
  `rate_changed_at`, `people_changed_at`. `state` is `draft` until a rate is
  applied, then `open`; an open season must have a complete rate copy for its
  method.
- `fitr_season_people` copies each person's name and relationship.
  `fitr_person_id` and `fitr_seasons.fitr_rate_id` are nullified when the
  person or rate is deleted.
- Precision: quantities `decimal(12,3)`, cash `decimal(19,4)`. Cash is shown
  rounded half up to the currency's minor unit (`FitrHelper#fitr_amount`), and
  the page says when a shown value was rounded.

## History integrity

- Calculations read only the season's own copy, never the current setting,
  rates, region or people.
- Editing a person, a rate, the region or the currency changes future seasons
  only. Deleting a person or rate nullifies the link; the copies stay.
- A season's rate and people change only through an explicit action that shows
  the difference first, needs confirmation and runs in one transaction:
  - `Fitr::RateChange` applies a rate, or replaces one and stamps
    `rate_changed_at`;
  - `Fitr::MethodChange` switches food ↔ cash on the season's own copy and
    stamps `rate_changed_at`; not allowed once payments exist;
  - `Fitr::PeopleChange` adds or removes people and stamps `people_changed_at`.

  Rate and method changes lock the season while they check its payments.
- Payments can be added, edited and deleted on any season, past ones included.
  They never touch the rate copy or people. They are saved under the same lock,
  so a method or currency can't change between a payment's check and its save.
- The test "editing and deleting people, rates and settings later leaves the
  season's numbers unchanged" in `test/controllers/fitr/seasons_controller_test.rb`
  guards these rules.

## Calculator and status

[`Fitr::Calculator`](../../app/models/fitr/calculator.rb) is the only place
figures come from; views and reviews never multiply or sum themselves.

- Required = people in the season × amount per person, in the season's unit or
  currency (`Fitr::Calculator.required_for` also backs the before/after figures
  in the change reviews).
- Paid = sum of payments; food is converted to the season's unit by plain
  metric conversion (`Fitr::Units`, kg ↔ g only). A payment in the wrong method
  or currency raises `Fitr::Calculator::MismatchError`; validation prevents it.
- Remaining = max(required − paid, 0); overpayment is shown separately.
- Status: `draft` (no rate applied) → `pending` (nothing paid) →
  `partially_paid` (0 < paid < required) → `completed` (paid ≥ required).
  `FitrHelper#fitr_status_tone` maps each to a `DS::Pill` tone.

## Rates and where they come from

- **Verified references** live in [`config/fitr/references.yml`](../../config/fitr/references.yml),
  loaded by `Fitr::References`. **Islamweb only**: each entry needs an https
  islamweb.net `source_url` (loading fails on any other host), a reference
  date, the exact point the fatwa supports, region, Hijri year, a food quantity
  and/or cash amount, and whether the source permits cash. The file is
  **empty** until the owner approves entries; candidates awaiting sign-off are
  in [`hackathon/zakat-al-fitr-islamweb-candidates.md`](../../hackathon/zakat-al-fitr-islamweb-candidates.md).
  Never add an entry that hasn't been read and approved, and never present one
  fatwa as a universal position.
- **User-provided rates** (`FitrRate`) are the user's own values. Wherever one
  appears it carries `fitr.user_provided` ("User-provided: not verified by
  Islamweb and not an official ruling in this app"), and applying one to a
  season needs an explicit confirmation, recorded in `unverified_confirmed_at`.
- One method per season: food **or** cash. Cash is offered only when the rate
  has a cash amount and, for a verified reference, its source permits cash.
- **Same Hijri year**: a season's rate must be for the season's own Hijri year.
  No other year is offered or accepted, even with confirmation
  (`FitrSeason#rate_matches_season`, `#reference_matches_season`).
- **Region**: only rates and references for the user's saved region are
  offered (`Fitr::RateChange.offered_rates` / `.offered_references`); one
  country's rate is never offered for another. The region stays empty until the
  user saves one; `Fitr::SettingSuggestion` only pre-fills the form from the
  family's country.

## Hijri year and Eid

- `Fitr::EidDate` reads the expected 1 Shawwal from the Umm al-Qura table
  (`Zakah::Calendar.for(:umm_al_qura)`), read-only. Years outside the table
  give no date, never a guess. Every page that shows the date also shows
  `fitr.eid_caveat` (the actual Eid may differ with local moon sighting).
- `Fitr::SeasonYear` gives the current Hijri year. A season can be started for
  the current year, and for the next one once this year's Eid has passed; the
  overview then suggests next year's season. `#past?` marks seasons whose Eid
  is behind us; their pages carry a "Past season" label.

## Routes and pages

Routes are in the `zakah/fitr` scope in [`config/routes.rb`](../../config/routes.rb);
controllers are in `app/controllers/fitr/`, views in `app/views/fitr/`, strings
in `config/locales/views/fitr/en.yml`.

| Page | Route | Notes |
| --- | --- | --- |
| Selection screen | `zakah_home#show` | Zakat al-Mal or Zakat al-Fitr |
| Overview | `fitr/seasons#current` | upcoming or current season, or the start form with active people ticked |
| History | `fitr/seasons#index` | one row per season, newest first: year, status, people, required, paid, remaining, method and origin |
| Season | `fitr/seasons#show` | calculation, payments, people, and the rate form and review |
| Change people | `fitr/selections#edit` / `#update` | review, then confirm |
| Switch method | `fitr/method_changes#edit` / `#update` | review, then confirm |
| Payments | `fitr/payments` | modal forms; delete asks for confirmation |
| People | `fitr/people` | modal forms |
| Settings | `fitr/rates#index`, `fitr/settings#edit` | region, currency, verified references, user rates |

Every page renders `fitr/_header` (title, preview pill and the sub-nav:
Overview, History, People, Settings; `FitrHelper#fitr_nav_section` picks the
active item). `Fitr::BaseController#default_breadcrumbs` gives Home › Zakah ›
Zakat al-Fitr › the page. UI follows the [design system](design-system.md):
`DS::*` components, functional tokens, `icon`, and `t()` for every string.

## Tests

- Models: `test/models/fitr_*_test.rb` and `test/models/fitr/` (calculator,
  Eid date, season year, references loader, rate/method/people changes).
- Controllers: `test/controllers/fitr/` and
  `test/controllers/zakah_home_controller_test.rb`, including cross-user 404s,
  the same-year and region rules, and history integrity.
- Helper: `test/helpers/fitr_helper_test.rb` (rounding and units).
- System: `test/system/fitr_test.rb` walks the whole flow: turn Zakah on, nav →
  selection screen → Zakat al-Fitr, region and currency, people, a
  user-provided rate, starting a season, applying the rate with its
  confirmation, a partial then a completing payment, and the History row.
  `test/system/zakah_test.rb` covers the nav and Zakat al-Mal.
- Data is set up inside each test; there are no Fitr fixtures. Controller tests
  pin dates with `travel_to`; the system test uses today's Hijri year from
  `Fitr::SeasonYear`.

## Future work

- **Reminders and emails.** None exist yet. `sidekiq-cron` (`config/schedule.yml`)
  and `ApplicationMailer` are in place; a reminder before the expected Eid would
  be a cron job plus a mailer, opt-in per user. Zakat al-Mal reminders are
  planned separately as R7 in [`hackathon/M2.md`](../../hackathon/M2.md); share
  the scheduling approach but keep the logic apart.
- **Sa' and mudd.** Quantities are `kg` or `g` only (`Fitr::Units`). Supporting
  sa'/mudd needs a sourced conversion per food, approved like a reference, not
  a fixed factor.
- **Arabic and RTL.** The UI is English through `t()`. `ar` is not in
  `LanguagesHelper::SUPPORTED_LOCALES`; adding it needs translations and an RTL
  layout review across the app, not only these pages.
