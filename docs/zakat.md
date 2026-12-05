# Zakat

Sure works out a user's zakat from the records it already holds: account
balances, transactions and exchange rates, plus metal prices it fetches. Every
amount is calculated on request, so adding, editing, deleting or importing
anything changes the result the next time the page loads. That includes
records dated in past months. Each line of the result names the ruling it
applied and the sources for that ruling. The user picks a madhab, can override
any single ruling, and can compare all five profiles side by side.

The feature is gated behind preview features (Settings → Preferences).

## What the user sees

| Page | Path | What it answers |
|---|---|---|
| Overview | `/zakat` | Status (due, paid, hawl in progress, below nisab, waiting for prices); the amount; why it is that amount; the Hijri start and due dates of the hawl; a chart of wealth against the nisab; the account-by-account receipt; month-by-month figures; past years; payments; the price behind the nisab; gold and silver entered by weight (metal, grams, karat or fineness, savings or jewelry, date acquired); harvests and livestock |
| Rules | `/zakat/rules` | The full rule catalog: every ruling, which schools hold it, its sources, and which one applies to the user |
| Settings | `/zakat/settings` | Choice of madhab, per-ruling overrides, numeric parameters (nisab grams, shares and pension percentages), the category or tag that marks payments, and a known hawl start date |

The zakat pages are in English only. They use Sure's own building blocks
(`DS::Card`, `DS::SegmentedControl`, `DS::Pill`, `DS::ProgressRing`,
`DS::Button`, `DS::Link`, design-token classes such as `bg-container`,
`bg-surface-inset`, `text-secondary`) and add no stylesheet of their own, so
they follow Sure's light and dark themes and look like any other Sure page.
The wealth-and-nisab chart is a small D3 Stimulus controller styled with the
same token classes as Sure's other charts. Dates are shown with the family's
date format and Hijri dates in English transliteration (for example
"15 Ramadan 1446").

## How it is calculated

```
balances (LOCF, FX to family currency)  ──►  daily zakatable wealth W(d)
metal prices (Frankfurter, gold-api, manual) ─► daily nisab N(d)
                    W, N, profile  ──►  HawlDetector  ──►  hawls + events
                                             │
          line items on the assessment date ─┴─► Result (status, due, receipt,
          payments ledger (FIFO by year) ───────► past years, monthly, warnings)
```

1. **Accounts.** These are the accounts that count in the user's finances:
   historical, included in reports, and owned by the user or shared with them
   and included. A shared account the user does not own counts 0% until they
   set their share, so one balance is never assessed twice within a family.
2. **Daily balances.** One SQL query (`Zakat::DailyBalances`) returns every day
   × account from the start of the history window to the assessment date. It
   carries the last balance forward and joins the exchange rate for the day
   into the family currency. A missing rate leaves that account out and raises
   a warning; it is never silently treated as zero.
3. **Treatment and weight.** Each account has a treatment (`Zakat::AccountTreatment`),
   inferred from its type and subtype and editable by the user:
   - cash, investment gold, trading shares, crypto, receivables and property
     held for sale count at 100%;
   - long-term shares count at the zakatable-assets proxy (30%, IIFA 121) or at
     market value;
   - retirement savings count in full, at the accessible share, or not until
     received;
   - jewelry counts at 0% or 100% depending on the madhab;
   - debts are deducted as the madhab says.

   W(d) = Σ max(value, 0) × weight × ownership − debt deductions.
4. **Nisab.** The weight and the metal come from the profile (and the user's
   overrides in Settings): 85 g of gold or 595 g of silver by default, 87.48 g
   / 612.36 g for Hanafis, and gold, silver, or the lower of the two as the
   profile says. Gold nisab = gold price per gram × gold grams; silver nisab =
   silver price per gram × silver grams. It is priced daily from the latest
   price on or before each day (see "Gold and silver prices" below).
5. **Hawl.** `Zakat::HawlDetector` walks the days.
   - A hawl starts the day wealth reaches the nisab and completes on the same
     Hijri date a year later (354–355 days), or 365 days on a solar year at
     2.5775%.
   - For the majority, a dip below the nisab restarts the hawl. For Hanafis
     only the start and end count, unless the wealth is lost entirely.
   - A known start date set by the user is taken as given.
6. **What is due.** If a hawl completed within the last lunar year, zakat is
   2.5% of wealth on its due date.
   - Payments settle the oldest unpaid year first.
   - Zakat still unpaid on a later due date is a debt that lowers that year's
     base, unless the profile deducts no debts.
   - A past year with zakat still unpaid raises a warning at the top of the
     page and is listed under Past years.
   - A hawl still running shows the projected amount and the days left.
7. **In kind.** Crops and livestock (`Zakat::Crops`, `Zakat::Livestock`) are
   assessed separately because they are paid from the produce or the herd.
   - **Crops** are charged at 10% if rain-fed, 5% if irrigated at cost, or 7.5%
     if mixed. Each madhab has its own nisab and its own list of zakatable
     crops. Olive zakat can be paid in oil.
   - **Livestock** follows the classical sheep, cattle and camel schedules, with
     grazing required or not depending on the madhab. Animals kept for sale
     count as trade goods.

Nothing calculated is stored. `zakat_snapshots` keeps only the last result per
profile, so the page can say what changed since the last visit: which accounts
moved, and which import or edited entries moved them.

## Rule catalog and profiles

- `config/zakat/rules.yml` has 26 topics and 48 rulings, each with an id (for
  example `HAWL-HNF`), English text (Arabic wording is kept in the file as
  reference data for the API, but no page displays it), the schools that hold it and
  its sources (54 cited).
- `config/zakat/profiles.yml` has five profiles: Hanafi, Maliki, Shafi'i,
  Hanbali and Contemporary (modern fiqh councils: IIFA, AAOIFI, Kuwait Zakat
  House). Each answers every topic and sets the numeric parameters.
- Rulings that are disputed within a school are marked `needs_verification`;
  the interface says so.

`Zakat::Rulebook` loads both files and raises on duplicate ids. Tests check
that every rule has text in both languages and at least one source, and that
every profile answers every topic with a known option.

## Gold and silver prices

| Source | Use | Key | Stored as |
|---|---|---|---|
| gold-api.com (`/price/XAU`, `/price/XAG`) | Live spot price for today, refreshed every 5 minutes | none; `GOLD_API_URL` overrides the host | `source = gold_api` |
| Frankfurter v2 (`/v2/rates?base=XAU&quotes=USD`), already Sure's default FX provider | Daily reference price for every past day (hawl window, monthly figures, past years), daily since 1999 | none; `FRANKFURTER_URL` | `source = frankfurter` |
| Manual entry | A price per gram or per troy ounce at a purity (21K = 21/24 pure), for one date | n/a | `source = manual`, `family_id` set |

**Units.** Both providers quote one troy ounce of pure metal in the requested
currency (Frankfurter's `XAU→USD 3,643.10` is dollars per ounce, not ounces
per dollar). Price per gram = price per troy ounce ÷ 31.1034768, kept to six
decimals with BigDecimal; amounts are rounded to cents only where they are
shown or compared with a balance.

**Traceability.** Every row of `zakat_metal_prices` keeps the metal, the date
it prices, the price per gram, the price as the source gave it
(`original_price`, `original_unit`), the currency, the source, the purity
(manual prices), the provider timestamp (`provider_observed_at`, gold-api's
`updatedAt`) and when Sure fetched or saved it (`fetched_at`).

**Live and reference prices stay apart.** A live quote is written for today
only and replaces only an earlier live quote. When the reference price for a
day is published it replaces that day's live quote; a live quote never
replaces a reference price, and syncs never touch a family's manual prices.

**Refreshing.** Pages never call a provider; they read stored rows.
- `ZakatLiveMetalPricesJob` runs every 5 minutes (`ZAKAT_LIVE_PRICES_CRON`);
  `ZakatMetalPricesSyncJob` refreshes recent reference days daily at 06:30.
  Both are registered at Sidekiq startup by `config/initializers/zakat.rb`, so
  `config/schedule.yml` is unchanged.
- A refresh is skipped while the last one is fresh: a Redis key lives for the
  provider's `Cache-Control: max-age` and at least 60 seconds. "Refresh prices"
  on the page enqueues at most one refresh a minute.
- Runs never overlap (Postgres advisory lock). Requests time out after 10 s
  (5 s to connect) and are retried at most twice with exponential backoff on
  429, 5xx and dropped connections; a failure is logged and the stored prices
  stay in use.
- The first visit in a currency, and the first save of settings, backfill the
  look-back window (up to three years and a month) once, guarded in Redis.
- Only the metal symbol and currency are sent to a provider. No balance,
  account or user data leaves Sure.

**Currencies.** Prices are fetched in the family's currency where the provider
supports it. Otherwise USD prices are converted with Sure's stored USD rate
dated on or before the price day; a later rate is never used.

**Missing and stale prices.**
1. Each day uses the latest price on or before it, never a later one.
2. The page shows the price date and source, and whether it is live, cached
   (live but not refreshed in 15 minutes), historical or manual.
3. A price more than 7 days older than the day it values is marked stale, with
   a warning.
4. A price can be entered by hand with its date, unit, currency and purity.
5. With no price on or before the date, the result is "Calculation pending",
   never zero, and a background fetch is requested.

**QA demo prices** are fixed family prices for every day from 2024-01-01 to
2026-12-01, so live and reference prices cannot change the QA results.

`bin/rails zakat:prices_smoke` calls both providers for real and prints what
they return; it writes nothing. The automated tests stub every provider call.

We looked at these sources and did not use them:

- **Twelve Data:** commodity history needs a paid plan.
- **Alpha Vantage:** keyed, 25 requests a day.
- **Aladhan:** the Hijri calendar is computed locally instead. This uses the
  tabular calendar, which stays within a day of Umm al-Qura; the tests check
  this against known month starts.
- **Nisab APIs:** no public nisab API exists.

## API

Read-only, under the `read` scope, for users with preview features enabled.
Users without them get `403 feature_disabled`.

| Endpoint | Returns |
|---|---|
| `GET /api/v1/zakat` | The result for the saved profile. `?madhab=` previews another profile without saving it, `?as_of=` assesses an earlier date, `?detail=false` drops line items |
| `GET /api/v1/zakat/lens` | All five profiles side by side |
| `GET /api/v1/zakat/rules` | The rule catalog |

Schemas live in `spec/support/zakat_api_schemas.rb` and are used inline by
`spec/requests/api/v1/zakat_spec.rb`, so `spec/swagger_helper.rb` is unchanged.

## Assistant tools

Four read-only tools are offered with the other preview tools (chat and MCP):

| Tool | Purpose |
|---|---|
| `get_zakat` | The same result as the page |
| `explain_zakat_rule` | A ruling, its alternatives, the schools that hold each one, and sources |
| `compare_zakat_madhabs` | The same records under all five profiles (the comparison page was removed from the web UI; this tool and `GET /api/v1/zakat/lens` remain) |
| `simulate_zakat` | What if, without saving: another madhab, other rulings, or hypothetical holdings such as "if I bought 2,000 of gold" |

`simulate_zakat` uses `Zakat::Scenario`, which weighs a hypothetical holding
with the same `AccountTreatment.weight_for` as a real account.

## Assumptions

- Zakat is an individual obligation, so the profile belongs to the user and not
  the family.
- The family's primary currency is the currency of every figure.
- Balances are taken at the end of each day; intra-day movements are not seen.
- Investment accounts are valued at their balance in Sure. The zakatable-assets
  proxy for long-term shares is a percentage (30% by default) rather than a
  look-through of each company's balance sheet.
- Credit cards and other liabilities owe their whole balance now. A loan
  deducts only the next 12 months' payments under the contemporary profile, and
  the user enters that amount.
- A payment counts as zakat when it is recorded on the zakat page (matching
  transactions by category or tag was removed). Transfers, pending
  transactions and split parents are excluded.
- History goes back at most three years and a month. A hawl that started before
  the first recorded balance is seen only if the user enters its start date.

## Not supported

The page warns where a case below could matter.

- Business inventory valuation, and a company's own zakat.
- Look-through of each fund's zakatable assets. The proxy percentage is used
  instead.
- Zakat al-fitr.
- Hanafi rules for the camel schedule above 120, where the count restarts. The
  majority schedule is applied, and the code says so.
- Rikaz and mining (khumus), and honey.
- Advance payment (ta'jil) is recorded as a payment but is not allocated to a
  future year beyond the running hawl.
- Wealth held for an orphan or minor by a guardian, which the user would record
  as a separate person.

Any ruling marked as needing verification, and any case the user is unsure of,
should go to a scholar. The page says this on every screen.

## Code map

| Area | Files |
|---|---|
| Rules and profiles | `config/zakat/*.yml`, `app/models/zakat/rulebook.rb`, `app/models/zakat/profile.rb` |
| Engine | `app/models/zakat/{dataset,daily_balances,account_treatment,nisab_series,hawl_detector,calculator,result,line_item,payment_ledger,fx,hijri}.rb` |
| In kind | `app/models/zakat/{crops,livestock,in_kind}.rb` |
| Gold and silver by weight | `app/models/zakat_metal_holding.rb`, `app/controllers/zakat/metal_holdings_controller.rb`, `app/views/zakat/_metal_holdings.html.erb`, `holding_parts` in `app/models/zakat/calculator.rb` |
| Lens, what-if, changes | `app/models/zakat/{lens,scenario,change_tracker}.rb` |
| Prices | `app/models/provider/gold_api.rb`, `app/models/zakat/{metal_price_sync,price_board,nisab_series}.rb`, `app/jobs/zakat_{metal_prices_sync,live_metal_prices}_job.rb`, `app/views/zakat/_prices.html.erb` |
| Storage | `db/migrate/2026120*_*zakat*.rb`, `app/models/zakat_*.rb` |
| Web | `app/controllers/zakat_controller.rb`, `app/controllers/zakat/*`, `app/views/zakat/*`, `app/helpers/zakat_helper.rb`, `app/javascript/controllers/zakat_*` |
| API and assistant | `app/controllers/api/v1/zakat_controller.rb`, `app/models/assistant/function/*zakat*` |
| Tests | `test/models/zakat/*`, `test/controllers/zakat*`, `test/controllers/api/v1/zakat_controller_test.rb`, `test/models/assistant/function/zakat_tools_test.rb`, `spec/requests/api/v1/zakat_spec.rb` |

## Trying it locally

```sh
bin/rails db:migrate
ZAKAT_QA_PASSWORD='a-local-password' bin/rails zakat:qa_demo   # isolated QA families and users
bin/rails test test/models/zakat test/controllers/zakat_controller_test.rb test/controllers/zakat
```

Sign in as `zakat-qa-main@example.test` and open `/zakat?as_of=2026-12-01`.
The QA demo never touches the original Sure demo user. See
`docs/zakat_integration.md` for the scenarios and their expected values.
