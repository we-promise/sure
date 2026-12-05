# Zakat al-Fitr: approved plan

Status: **Phases 1–5 implemented** on branch `claude/fervent-cerf-ohqszn`
(not merged). The module is described in
[`docs/llm-guides/zakat-al-fitr.md`](../docs/llm-guides/zakat-al-fitr.md).
`config/fitr/references.yml` stays empty until the owner approves Islamweb
entries. Further changes still need the owner's explicit approval.

## Scope

- All existing Zakah work (settings, account/debt classifications, nisab, hawl,
  madhab rulings, `Zakah::Calculator`, the six-step page at `/zakah`, its
  tests) is **Zakat al-Mal**. It must not change.
- Zakat al-Fitr is a **separate module** with its own models, tables,
  calculations, settings, payments and history. It reuses no Zakat al-Mal
  logic (nisab, hawl, classifications, debt rules, calculator).
- Both sit under one "Zakah" nav entry and the same toggle + preview gate
  (`ZakahFeatureGuardable`).
- Note: `hackathon/M2.md` lists a zakat al-fitr calculator under "Not
  recommended". The owner has overridden that; leave M2.md as is unless asked.

## Final decisions

| # | Decision |
|---|---|
| A | Expected 1 Shawwal comes from the existing Umm al-Qura table (`Zakah::Calendar.for(:umm_al_qura)`), **read-only**, through a Fitr adapter `Fitr::EidDate`. Shown as "expected per the Umm al-Qura calendar; the actual Eid may differ with local moon sighting". Years outside the table (1356–1499 AH) show no date; never guess. |
| B | The nav "Zakah" item opens a new selection screen (`/zakah/home`) with two cards: Zakat al-Mal → `/zakah` (unchanged) and Zakat al-Fitr → `/zakah/fitr`. |
| C | **Islamweb only** for verified references. Each verified entry stores the islamweb.net URL, reference date, and the exact point it supports. No other fatwa sites or bodies. Never treat one fatwa as a universal position. |
| D | One method per season: food **or** cash; no mixing. Region setting per user. Rates are per region **and** per Hijri year; never global; one country's rate is never offered for another. If no verified Islamweb amount exists for the region and year, the user enters a custom value labelled "User-provided: not verified by Islamweb and not an official ruling in this app", applied only after an explicit confirmation. |
| E | Units: `kg` and `g` only. No sa'/mudd conversion now. kg↔g conversion of payments is plain metric conversion. |
| F | No reminders or emails now; document as future work (sidekiq-cron + `ApplicationMailer` exist; Zakat al-Mal reminders are planned in M2 R7). |
| G | English UI through `t()`. No Arabic or RTL (`ar` isn't in `SUPPORTED_LOCALES`). |
| H | A new season pre-selects all active people; the user can untick any. Inactive people can't join new seasons but stay in past ones. |
| 1 | Sources: Islamweb only (see C). Expect most regional cash values to be user-provided, since Islamweb rarely publishes yearly per-country amounts. |
| 2 | A season's rate must be from the **same Hijri year** as the season. No other year, even with confirmation. |
| 3 | Payments on past seasons can be added, edited and deleted (with confirmation). A season's rate and people stay as saved; they change only through an explicit "re-apply rate" / "edit people" action that shows the difference, needs confirmation, runs in one transaction, and stamps `rate_changed_at` / `people_changed_at`. |
| 4 | The current Hijri year comes from Umm al-Qura automatically. After 1 Shawwal has passed, the page suggests creating the next year's season. |

## Data model

```
users ─┬─ 1:1 ─ fitr_settings
       ├─ 1:N ─ fitr_people
       ├─ 1:N ─ fitr_rates            (user-provided values)
       └─ 1:N ─ fitr_seasons ─┬─ 1:N ─ fitr_season_people ── N:1 (nullable) ─ fitr_people
                              └─ 1:N ─ fitr_payments
Verified Islamweb references: config/fitr/references.yml (reviewed in PRs), not a table
```

| Table | Columns | Constraints |
|---|---|---|
| `fitr_settings` | user_id, region (ISO country code), currency | user_id unique; region nil until the user picks one (prefill suggestion from the family's country, never saved silently) |
| `fitr_people` | user_id, name, relationship, active | relationship in self/spouse/child/dependent/other; name required |
| `fitr_rates` | user_id, region, hijri_year, food_type, quantity_per_person, unit, cash_per_person, currency, source_url, reference_on, notes | quantity > 0 with unit in kg/g when set; cash > 0 with currency when set; at least one of food or cash; no NaN |
| `fitr_seasons` | user_id, hijri_year, state (draft/open), method (food/cash), **rate copy:** region, origin (verified/user_provided), reference_key, fitr_rate_id (nullable, nullify on delete), food_type, quantity_per_person, unit, cash_per_person, currency, source_url, reference_on, unverified_confirmed_at; eid_expected_on, rate_changed_at, people_changed_at | `[user_id, hijri_year]` unique; an open season has a complete rate copy for its method; user_provided needs `unverified_confirmed_at`; the applied rate's hijri_year must equal the season's |
| `fitr_season_people` | fitr_season_id, fitr_person_id (nullable, nullify on delete), name, relationship (copies) | `[season, person]` unique |
| `fitr_payments` | fitr_season_id, quantity + unit **or** amount + currency, paid_on, recipient, notes | exactly one of food/cash; positive; no NaN; must match the season's method; cash currency must equal the season's |

Precision: quantities decimal(12,3); cash decimal(19,4), rounded half up to the
currency's minor unit when shown. Foreign keys cascade from user and season.

**References file** (`config/fitr/references.yml`): each entry has region,
hijri_year, food_type, quantity + unit, cash_per_person + currency when
applicable, whether cash is permitted, an islamweb.net `source_url` (a test
rejects any other host), reference date, and the point the fatwa supports.
Starts **empty**; an entry is added only after its fatwa is read and the owner
approves it. Cash is offered only if the chosen rate has a cash value and, for
a verified entry, its source permits cash.

## History integrity

- Calculations read only the season's own copy, never current settings,
  rates, region or people.
- Editing a person, a saved rate, the region or currency changes future
  seasons only.
- Deleting a person or rate nullifies the link; the season keeps its copies.
- A test changes all of these after a season exists and asserts the season's
  numbers are unchanged.

## Calculator and status (`Fitr::Calculator`, PORO)

- Required = selected people × amount per person, in the season's unit or currency
  (test-only examples: 5 × 2.5 kg = 12.5 kg; 5 × 10 ILS = 50.00 ILS).
- Paid = sum of payments (food converted to the season's unit, kg↔g only).
- Remaining = max(required − paid, 0); overpayment shown separately.
- Status: draft (no rate applied) → pending (nothing paid) → partially paid
  (0 < paid < required) → completed (paid ≥ required only).

## Routes and pages

```ruby
get "zakah/home", to: "zakah_home#show", as: :zakah_home   # selection screen
scope "zakah/fitr", module: :fitr, as: :fitr do
  root "seasons#current"                                  # Overview
  resources :people, except: :show
  resources :rates, except: :show                         # Settings
  resource  :setting, only: %i[edit update]               # region, currency
  resources :seasons, only: %i[index show create update] do   # index = History
    resource :selection, only: %i[edit update]            # explicit people change
    resources :payments, except: %i[index show]
  end
end
```

Pages: selection screen; Overview (current season, expected Eid, people, rate
with source/origin/date, calculation, payments, remaining, status, empty states);
People; season people; Payments (modal forms); History (year, people, required,
paid, remaining, status; opens read-only except payments); Settings (region,
currency, user rates, verified references with sources). DS components only,
`t()` strings, confirm dialogs for destructive actions. All lookups via
`Current.user` (another user's id → 404).

## Files

Created: migration `db/migrate/2026…_create_fitr_tables.rb`;
`app/models/fitr_{setting,person,rate,season,season_person,payment}.rb`;
`app/models/fitr/{calculator,eid_date,references}.rb`;
`config/fitr/references.yml`; `app/controllers/zakah_home_controller.rb`;
`app/controllers/fitr/*`; `app/views/zakah_home/*`, `app/views/fitr/**`;
`config/locales/views/{zakah_home,fitr}/**/en.yml`,
`config/locales/models/fitr_*/en.yml`; tests mirroring all of these;
`docs/llm-guides/zakat-al-fitr.md` (Phase 5).

Touched outside Fitr (only these): `app/helpers/application_helper.rb` (nav
item → selection screen, active on any `/zakah` path); the nav-link assertions
in `test/controllers/zakah_controller_test.rb` and `test/system/zakah_test.rb`;
`app/models/user.rb` (`has_many`/`has_one` for Fitr); `config/routes.rb`
(additions only); `db/schema.rb` (generated).

**Not touched:** any Zakat al-Mal model, calculation, calendar, view,
controller or locale.

## Phases (approval needed before each)

1. Selection screen + nav; migration; all models with validations and DB
   constraints; `Fitr::Calculator`, `Fitr::EidDate`, references loader (empty);
   model and calculator tests.
2. People, settings/region, user rates, seasons (pre-selected people, rate
   copy, same-year rule); then research Islamweb fatwas and present candidate
   entries with quotes for sign-off; controller tests incl. cross-user access.
3. Calculator UI (food/cash where allowed), validation, rounding.
4. Payments, remaining amount, status, overpayment.
5. History page, polish, system test, docs (future work: reminders, sa'/mudd,
   Arabic/RTL).

## Tests (Minitest; set up data in each test, no shared fixture rows)

People CRUD; season creation and people selection; food and cash calculations;
precision and rounding; multiple, partial, complete and over-payments;
remaining amount; negative/zero/NaN and wrong unit/method/currency; rate from
another Hijri year rejected; another region's rates never offered; history
unchanged after later edits; cross-user access (404); seasons independent;
1 Shawwal for a known year and a year outside the table.

## Rules for implementation sessions

- Do not change Zakat al-Mal logic or files (beyond the list above).
- Do not commit or push unless the owner asks. No destructive DB or git
  commands (no reset, no checkout over changes) without explaining the impact
  and getting approval.
- No new dependencies without approval. No invented rulings; unverified values
  are always labelled.
- Run tests for real and report results accurately. Before a PR, run the
  checklist in `docs/llm-guides/development.md`.

## Starting state (as of 2026-12-05)

- `main` at `4c37f23` (PR #18). Fitr tables and code do not exist.
- Work on a branch from the latest `main`.

### Prompt to start a new session

> Read `hackathon/zakat-al-fitr-plan.md` and `AGENTS.md`. Confirm the git
> state, create a branch from the latest `main`, and propose the Phase 1
> changes before writing code. Wait for my approval.
