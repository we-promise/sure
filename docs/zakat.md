# Zakat in Sure

This is the single reference for the zakat feature: what it does, the rules
it implements and their sources, its assumptions and known limits, how it was
added to Sure, how to run, test and deploy it.

Sure works out a user's zakat from the records it already holds (account
balances, transactions, exchange rates), plus gold and silver prices it
fetches and anything the user enters on the zakat page. Every amount is
calculated on request, so adding, editing, deleting or importing anything,
including records dated in past months, changes the result the next time the
page loads. Each line of the result names the ruling it applied and that
ruling's sources.

> These figures help the user; they are not a fatwa. Rulings marked
> "needs verification", and any case the user is unsure of, should go to a
> scholar they trust. The app says this on every zakat screen.

**Contents**

1. [Quick start](#1-quick-start)
2. [What the user sees](#2-what-the-user-sees)
3. [Rules implemented](#3-rules-implemented)
4. [How the amount is calculated](#4-how-the-amount-is-calculated)
5. [Gold and silver](#5-gold-and-silver)
6. [Sources](#6-sources)
7. [Assumptions](#7-assumptions)
8. [Known limits and unsupported cases](#8-known-limits-and-unsupported-cases)
9. [AI assistant](#9-ai-assistant)
10. [API](#10-api)
11. [Sign-in and accounts](#11-sign-in-and-accounts)
12. [How it was added to Sure](#12-how-it-was-added-to-sure)
13. [Data model](#13-data-model)
14. [QA demo and expected values](#14-qa-demo-and-expected-values)
15. [Running locally](#15-running-locally)
16. [Deploying on Render](#16-deploying-on-render)
17. [Tests and checks](#17-tests-and-checks)
18. [Code map](#18-code-map)

---

## 1. Quick start

| What | Where |
|---|---|
| Code | `mahmoudazeezeh/sure`, branch `feature/zakat` (a fork of `we-promise/sure`) |
| Live trial deploy | https://sure-zakat.onrender.com (Render free plan; sleeps after 15 minutes idle) |
| Local | http://localhost:3000 with the dev container (see [section 15](#15-running-locally)) |
| Zakat pages | `/zakat`, `/zakat/rules`, `/zakat/settings` |

Demo logins (fake data):

| Account | Email | Password | Where |
|---|---|---|---|
| Sure demo family | `user@example.com` | `Password1!` | Local (`bin/rails demo_data:default`) and the Render trial |
| Zakat QA, Contemporary | `zakat-qa-main@example.test` | the `ZAKAT_QA_PASSWORD` you chose | Local only (`zakat:qa_demo` refuses to run in production) |
| Zakat QA, Maliki | `zakat-qa-partner@example.test` | same | Local only |
| Zakat QA, Hanafi with debts | `zakat-qa-debts@example.test` | same | Local only |
| Zakat QA, shared account | `zakat-qa-shared@example.test` | same | Local only |

The zakat pages are a Sure preview feature: turn on preview features in
Settings → Preferences (the demo users already have it on).

## 2. What the user sees

| Page | Path | What it answers |
|---|---|---|
| Overview | `/zakat` | Status (due, paid, hawl in progress, below nisab, waiting for prices); the amount and why; the Hijri start and due dates of the hawl; a chart of wealth against the nisab; the account-by-account receipt; month-by-month figures; past years still unpaid; payments; the gold and silver prices behind the nisab; **gold and silver entered by weight**; crops and livestock |
| Rules | `/zakat/rules` | The full rule catalog: every ruling, which schools hold it, its sources, and which one applies to the user |
| Settings | `/zakat/settings` | The madhab, and per-ruling overrides |

- The madhab can also be chosen at sign-up ("Decide later" is the default).
- The "Numbers" (nisab grams, shares and pension percentages) and "Payments and
  the hawl" (payment category or tag, known hawl start) sections were removed
  from Settings; the madhab's default values apply. The "Madhab lens"
  comparison page was removed from the web interface; the comparison is still
  available through the API and the AI assistant.
- The pages are in English and use Sure's own components (`DS::Card`,
  `DS::SegmentedControl`, `DS::Pill`, `DS::ProgressRing`, `DS::Button`,
  `DS::Link`, `DS::Disclosure`) and design tokens (`bg-container`,
  `bg-surface-inset`, `text-secondary`). No stylesheet of their own, so they
  follow Sure's light and dark themes. The wealth-and-nisab chart is a small D3
  Stimulus controller styled like Sure's other charts. Dates use the family's
  date format; Hijri dates are in English transliteration ("15 Ramadan 1446").

## 3. Rules implemented

The rule catalog is data, not code:

- `config/zakat/rules.yml`: 26 topics and 48 rulings. Each has an id (for
  example `HAWL-HNF`), English text, the schools that hold it and its sources
  (54 cited). Arabic wording is kept in the file as reference data for the API;
  no page displays it.
- `config/zakat/profiles.yml`: five profiles, each answering every topic and
  setting the numeric parameters.
- Rulings disputed within a school are marked `needs_verification`, and the
  interface says so.
- `Zakat::Rulebook` loads both files and raises on duplicate ids. Tests check
  that every ruling has at least one source and that every profile answers
  every topic with a known option.

### Profiles (madhabs)

| Profile | Nisab | Hawl | Debts | Women's jewelry |
|---|---|---|---|---|
| **Contemporary** (default; IIFA, AAOIFI, Kuwait Zakat House) | Gold, 85 g | Nisab must hold the whole lunar year | Deduct only what falls due within 12 months | Zakatable |
| Hanafi | Lower of gold (87.48 g) and silver (612.36 g) | Only the start and end of the year count | Deducted | Zakatable |
| Maliki | Gold 85 g / silver 595 g | Nisab must hold the whole year | Reduce monetary wealth only | Exempt (personal use) |
| Shafi'i | Gold 85 g / silver 595 g | Nisab must hold the whole year | Not deducted | Exempt (personal use) |
| Hanbali | Gold 85 g / silver 595 g | Nisab must hold the whole year | Deducted | Exempt (personal use) |

Any single ruling can be overridden in Settings → Rules. Changing the madhab
keeps the overrides; clearing them is a separate button with a confirmation.

## 4. How the amount is calculated

```
balances (last value carried forward, FX to family currency) ─► daily zakatable wealth W(d)
gold and silver entered by weight × that day's price ──────────┘
metal prices (Frankfurter, gold-api, manual) ─► daily nisab N(d)
                    W, N, profile  ──►  HawlDetector  ──►  hawls + events
                                             │
          line items on the assessment date ─┴─► Result (status, due, receipt,
          payments ledger (oldest year first) ──► past years, monthly, warnings)
```

1. **Accounts that count:** the accounts in the user's finances (historical,
   included in reports, owned by the user or shared with them and included).
   A shared account the user does not own counts 0% until they set their
   share, so one balance is never assessed twice within a family.
2. **Daily balances:** one SQL query (`Zakat::DailyBalances`) returns every
   day × account from the start of the history window to the assessment date,
   carrying the last balance forward and converting with that day's exchange
   rate. A missing rate leaves the account out with a warning; it is never
   treated as zero. A rate dated after the assessment date is never used.
3. **Treatment and weight** (`Zakat::AccountTreatment`), inferred from the
   account type and subtype and editable per account:
   - cash, bullion and gold funds, trading shares, crypto, collectible debts
     and property held for sale: 100%;
   - long-term shares: the zakatable-assets proxy (30%, IIFA 121) or full
     market value;
   - retirement savings: in full, at the accessible share, or not until
     received;
   - jewelry: 0% or 100% per the madhab;
   - debts: deducted as the madhab says.

   W(d) = Σ max(value, 0) × weight × ownership + gold and silver by weight
   − debt deductions.
4. **Nisab:** price per gram × the profile's grams (85 g gold or 595 g silver;
   87.48 g / 612.36 g for Hanafis), using gold, silver or the lower of the two
   as the profile says. The price for a day is the latest price **on or
   before** that day, never a later one.
5. **Hawl** (`Zakat::HawlDetector`): starts the day wealth reaches the nisab
   and completes on the same Hijri date a year later (354–355 days), or 365
   days on a solar year at 2.5775%. For the majority a dip below the nisab
   restarts it; for Hanafis only the start and end count, unless the wealth is
   lost entirely.
6. **What is due:** 2.5% of zakatable wealth on the due date of a hawl that
   completed within the last lunar year.
   - Payments settle the oldest unpaid year first.
   - Zakat still unpaid from an earlier year is a debt that lowers the next
     year's base, unless the profile deducts no debts.
   - A past year still unpaid raises a warning and is listed under Past years.
   - A hawl still running shows the projected amount and the days left.
7. **In kind** (`Zakat::Crops`, `Zakat::Livestock`), assessed separately
   because they are paid from the produce or the herd:
   - crops at 10% rain-fed, 5% irrigated at cost, 7.5% mixed, with each
     madhab's nisab (five awsuq) and list of zakatable crops; olive zakat can
     be paid in oil;
   - livestock on the classical sheep, cattle and camel schedules, with
     grazing required or not per madhab; animals kept for sale count as trade
     goods.

Nothing calculated is stored. `zakat_snapshots` keeps only the last result per
profile, so the page can say what changed since the last visit: which
accounts moved, and which import or edited entries moved them.

## 5. Gold and silver

### Gold and silver entered by weight

The "Gold and silver" section on the overview adds bars, coins or jewelry
without creating an account:

| Field | Values |
|---|---|
| Metal | Gold or silver |
| Weight | Grams |
| Purity | Gold 24k (99.9%), 22k (91.7%), 21k (87.5%), 18k (75%), 14k (58.3%); silver 999, 958, 925 (sterling), 900, 800 |
| Held as | Savings (bars, coins) or jewelry worn |
| Date acquired | Optional; blank means owned for the whole look-back |
| Name | Optional label |

- Value on a day = grams × purity × that day's price per gram of pure metal.
- Savings count in full (the bullion treatment); jewelry follows the madhab's
  jewelry ruling (zakatable for Hanafis and Contemporary, exempt for the
  majority).
- The value is added to the accounts every day, so it counts toward the nisab,
  the hawl, the receipt (one line per item) and the amount due.
- The list shows each item's pure weight, today's value and whether it counts
  under the user's madhab; the receipt values it on the due date, so the two
  can differ when the price moved.
- Making charges and gemstones are not valued.

### Prices

| Source | Use | Key | Stored as |
|---|---|---|---|
| gold-api.com (`/price/XAU`, `/price/XAG`) | Live spot price for today, refreshed every 5 minutes and by "Refresh prices" | none (`GOLD_API_URL` overrides the host) | `source = gold_api` |
| Frankfurter v2 (`/v2/rates?base=XAU&quotes=USD`), Sure's default FX provider | Daily reference price for every past day, since 1999 | none (`FRANKFURTER_URL`) | `source = frankfurter` |
| Manual entry | A price per gram or per troy ounce at a purity, for one date | n/a | `source = manual`, `family_id` set |

- **Units:** both providers quote one troy ounce of pure metal. Price per gram
  = price per troy ounce ÷ 31.1034768, kept to six decimals with BigDecimal;
  amounts are rounded to cents only where shown or compared.
- **Traceability:** each row of `zakat_metal_prices` keeps the metal, date,
  price per gram, the price as given (`original_price`, `original_unit`),
  currency, source, purity (manual), provider time (`provider_observed_at`)
  and fetch time (`fetched_at`).
- **Live and reference stay apart:** a live quote is written for today only
  and replaces only an earlier live quote; the day's reference price replaces
  it; nothing replaces a family's manual prices.
- **Refreshing:** pages never call a provider; they read stored rows.
  `ZakatLiveMetalPricesJob` runs every 5 minutes (`ZAKAT_LIVE_PRICES_CRON`)
  and `ZakatMetalPricesSyncJob` refreshes recent reference days daily at
  06:30, both registered at Sidekiq start by `config/initializers/zakat.rb`.
  A refresh is skipped while the last one is fresh (Redis key for the
  provider's `Cache-Control: max-age`, at least 60 s); runs never overlap
  (Postgres advisory lock); requests time out after 10 s and retry at most
  twice on 429, 5xx and dropped connections; on failure the stored prices stay
  in use. The first visit in a currency backfills the look-back window once.
- **Privacy:** only the metal symbol and currency are sent to a provider.
- **Currencies:** fetched in the family currency where supported; otherwise
  USD prices are converted with Sure's stored USD rate dated on or before the
  price day.
- **Missing or stale:** the page shows the price date, source and whether it
  is live, cached, historical or manual; a price more than 7 days older than
  the day it values is marked stale; with no price at all the result is
  **"Calculation pending"**, never zero, and a fetch is requested.
- `bin/rails zakat:prices_smoke` calls both providers and prints what they
  return; it writes nothing. Automated tests stub every provider call.
- Not used: Twelve Data (paid history), Alpha Vantage (25 requests a day),
  Aladhan (the Hijri calendar is computed locally with the tabular calendar,
  within a day of Umm al-Qura; tests check known month starts), nisab APIs
  (none public).

## 6. Sources

Each ruling in `config/zakat/rules.yml` lists the sources it relies on (54
cited). The main ones:

- **Qur'an and hadith collections:** Sahih al-Bukhari, Sahih Muslim, Sunan Abi
  Dawud, Jami' al-Tirmidhi, al-Muwatta (via dorar.net references).
- **Classical fiqh of each school** for nisab, hawl, debts, jewelry, crops and
  livestock.
- **International Islamic Fiqh Academy (IIFA) resolutions:** 1 (1/2) on debts,
  2 (2/2) on rented buildings, 28 (3/4) on company shares, 121 (3/13) on shares
  held for income (the 30% proxy), 143 (1/16) on end-of-service benefits.
- **AAOIFI Shari'ah Standard No. 35 (Zakah):** cited from secondary
  descriptions; the standard itself is paywalled and was **not read directly**.
- **Fiqh Council of North America** on retirement funds.
- **Fatwa bodies:** Dar al-Ifta al-Misriyyah, Kuwait Zakat House, Yusuf
  al-Qaradawi's *Fiqh al-Zakah* on the nisab, SeekersGuidance on the Hanafi
  nisab.
- **Price data:** Frankfurter (https://frankfurter.dev) and gold-api.com.

## 7. Assumptions

- Zakat is an individual obligation: the profile belongs to the user, not the
  family.
- Every figure is in the family's primary currency.
- Balances are taken at the end of each day; movements within a day are not
  seen.
- Investments are valued at their balance in Sure. Long-term shares use a
  percentage proxy (30% by default) instead of each company's balance sheet.
- Credit cards and other liabilities owe their whole balance now; under the
  Contemporary profile a loan deducts only the next 12 months' payments, which
  the user enters.
- **Zakat paid** comes only from payments recorded on the zakat page ("Record
  a payment"). Transactions are not matched by category or tag, so ordinary
  income such as salary never counts as zakat paid.
- Nisab weights and percentages are the madhab's defaults (85 g / 595 g,
  Hanafi 87.48 g / 612.36 g, 30% long-term shares).
- History goes back at most three years and a month. A hawl that started
  before the first recorded balance cannot be detected.
- Spot prices are per troy ounce of pure (24k) metal.
- Gold or silver entered without a date acquired is owned for the whole
  look-back, so earlier unpaid years show up; a date acquired starts counting
  it from that day. Weight and purity are the user's own figures.

## 8. Known limits and unsupported cases

The page warns where a case below could matter.

- **Not supported:** business inventory valuation and a company's own zakat;
  look-through of each fund's zakatable assets (the proxy is used); zakat
  al-fitr; rikaz, mining and honey; wealth held for an orphan or minor.
- **Hanafi camel schedule above 120** (where the count restarts) uses the
  majority schedule, and the code says so.
- **Advance payment (ta'jil)** is recorded as a payment but not allocated to a
  future year beyond the running hawl.
- **Prices** depend on two free providers. If both fail, the page shows
  "Calculation pending" or the last stored price with its date. Frankfurter
  publishes on banking days only, so weekends use the previous day.
- **Rulings marked "needs verification"** are disputed within a school; the
  interface flags them.
- **Madhab lens** page removed from the web interface (API and assistant
  keep the comparison).
- **Preview feature:** zakat pages require preview features for the user.
- **Interface language:** English only.
- **AI assistant:** answers come from the same calculation through tools, but
  the model can still word things imperfectly and is not a scholar.
- **Render free plan:** sleeps after 15 minutes idle (about a minute to wake),
  512 MB of memory, free database expires after 30 days (see
  [section 16](#16-deploying-on-render)).

## 9. AI assistant

Sure's assistant (Settings → AI, chat at `/chats`) answers zakat questions by
**function calling**, not by retrieval over documents: the model picks a tool,
the tool runs the same zakat engine on the user's live data, and the model
words the answer. Its figures therefore match the page.

| Tool | Purpose |
|---|---|
| `get_zakat` | The same result as the page |
| `explain_zakat_rule` | A ruling, its alternatives, the schools that hold each one, and sources |
| `compare_zakat_madhabs` | The same records under all five profiles |
| `simulate_zakat` | What if, without saving: another madhab, other rulings, or hypothetical holdings ("if I bought 2,000 of gold"), weighed with the same `AccountTreatment.weight_for` as a real account (`Zakat::Scenario`) |

The tools are read-only and offered to preview users in chat and over MCP.

**Model:** Google Gemini through its OpenAI-compatible endpoint:

| Variable | Value |
|---|---|
| `OPENAI_ACCESS_TOKEN` | Gemini API key (secret) |
| `OPENAI_URI_BASE` | `https://generativelanguage.googleapis.com/v1beta/openai` |
| `OPENAI_MODEL` | `gemini-3.5-flash` |

Replies are generated by a background job (`AssistantResponseJob`, queue
`ai_high_priority`) and streamed to the browser over Action Cable, so a worker
must be running (locally Sidekiq; on Render the jobs run inside Puma).

**RAG:** Sure also has optional document search over uploaded files
(`search_family_files`, a vector store). It is not configured here: it needs
OpenAI's hosted vector store (a real OpenAI key) or pgvector plus an
embeddings model (`VECTOR_STORE_PROVIDER=pgvector`, `EMBEDDING_*`).

## 10. API

Read-only, under the `read` scope, for users with preview features (others get
`403 feature_disabled`).

| Endpoint | Returns |
|---|---|
| `GET /api/v1/zakat` | The result for the saved profile. `?madhab=` previews another profile without saving, `?as_of=` assesses an earlier date, `?detail=false` drops line items |
| `GET /api/v1/zakat/lens` | All five profiles side by side |
| `GET /api/v1/zakat/rules` | The rule catalog |

Schemas live in `spec/support/zakat_api_schemas.rb`, used inline by
`spec/requests/api/v1/zakat_spec.rb`.

## 11. Sign-in and accounts

- **Email and password:** Sure's own sign-up and sign-in. `ONBOARDING_STATE=open`
  lets anyone sign up.
- **Sign in with Google:** Sure's own Google OAuth provider, turned on when
  both `GOOGLE_OAUTH_CLIENT_ID` and `GOOGLE_OAUTH_CLIENT_SECRET` are set. The
  Google Cloud OAuth client must list the callback of each place the app runs
  as an authorized redirect URI:
  - `http://localhost:3000/auth/google_oauth2/callback` (dev container),
  - `https://sure-zakat.onrender.com/auth/google_oauth2/callback` (Render).

  While the app is in Google's testing mode, only the test users added under
  Google Auth Platform → Audience can sign in.
- The login page always shows "Sign in with Google": without a configured
  client the button reloads the page with a notice that Google sign-in is not
  set up yet (approved exception 5).

## 12. How it was added to Sure

The feature came from an edited project ("Mizan") and was re-applied to an
unmodified Sure:

- **Base:** `we-promise/sure` at commit
  `fc05655241c5e77784a5c0d7409d58169d0cde19` (tree
  `0ee564f7378d5206d332f7e35486b0b39618ae4c`).
- **Additions only, plus approved exceptions.** No file tracked at the base
  commit is deleted, renamed or re-moded. Apart from the files listed below,
  each changed in its own `EXCEPTION (approved)` commit, every original file is
  byte-identical (checked by SHA-256 and `git diff --name-status <base> HEAD`).
- **Sure's demo data is never touched.** The edited project's `zakat:demo`
  wrote into the original demo user, so it was replaced by the isolated
  `zakat:qa_demo`.

### Where each piece plugs in

| Need | Original file the edited project changed | How it is done here |
|---|---|---|
| Routes (`/zakat…`, `/api/v1/zakat…`) | `config/routes.rb` | `config/initializers/zakat.rb` with `Rails.application.routes.append`; none of the paths exist in `routes.rb` |
| `user.zakat_profile` and similar | `user.rb`, `account.rb`, `family.rb` | Explicit queries (`ZakatProfile.find_by(user:)`); deleting a user, account or family removes zakat rows through `ON DELETE CASCADE` |
| Daily price cron | `config/schedule.yml` | Registered at Sidekiq start with `Sidekiq::Cron::Job.create`, like Sure's own schedulers |
| API schemas | `spec/swagger_helper.rb` | `spec/support/zakat_api_schemas.rb` |
| Arabic i18n parity test | `test/i18n_test.rb` | Dropped with the Arabic interface |
| Glass stylesheet | new `zakat_glass.css` | Not carried over; Sure's components and tokens |
| Sidebar "Zakat" item | helper, layout, two locale files | Approved exception 1 |
| Assistant and MCP tools | `assistant.rb`, `docs/hosting/mcp.md` | Approved exception 2 |
| Madhab at sign-up | onboarding preferences view, `UsersController#update` | Approved exception 3 |
| `db/schema.rb` | `db/schema.rb` | Approved exception 4 |
| "Sign in with Google" always shown | `sessions/new.html.erb` | Approved exception 5 |

### Approved exceptions

1. **Sidebar item:** `zakat_nav_item` (preview-gated like Plan and Portfolio)
   in `ApplicationHelper`, one line in the layout's nav array, `nav.zakat` and
   `breadcrumbs.zakat` strings. It shows in the desktop rail and the mobile bar.
2. **Assistant and MCP tools:** the four zakat tools in
   `Assistant::PREVIEW_FUNCTION_CLASSES`, listed in `docs/hosting/mcp.md`.
3. **Madhab during sign-up:** the onboarding preferences step renders
   `zakat/_signup_madhab_field`, and `UsersController#update` calls
   `ZakatProfile.record_signup_choice!` after a successful save.
4. **`db/schema.rb`:** the zakat tables, indexes, constraints and one enum,
   added with minimal edits (no unrelated table reordered).
5. **"Sign in with Google" on the login page:** one render line in
   `sessions/new.html.erb` renders `sessions/_google_sign_in_fallback`.

The patches for 1, 2 and 4 are kept in `docs/zakat_integration/proposed/`. The
list of exception files is checked by the integrity script on every commit.

### Changes compared with the edited project

- Associations replaced by explicit queries.
- Arabic interface removed (`?lang=ar`, RTL, `ar.yml`, Arabic Hijri month
  names); rule and profile labels are English.
- Decoration removed (glass, aurora, tilt, rotating coin, gauge, count-up and
  their Stimulus controllers); pages rebuilt with Sure's components.
- **Engine fix:** `Zakat::DailyBalances` could fill a day with an exchange
  rate published after the assessment date. It is now bounded by that date;
  the account is left out with a `missing_rate` warning. Regression test:
  `CalculationMatrixTest` "a rate dated after the assessment date is never
  used".
- Later in this project: Madhab lens page removed; "Numbers" and "Payments and
  the hawl" settings removed; gold and silver by weight added; Gemini
  assistant and Google sign-in configured; Render blueprint added.

### Profiles: defaults and changes

- One `zakat_profiles` row per user (unique index).
- **Existing users** get a Contemporary profile from migration
  `20261205090000_add_zakat_profile_defaults` (`madhab_source =
  existing_user_default`; `ON CONFLICT DO NOTHING`, so an explicit choice is
  never overwritten). The overview notes "Default profile — choose your madhab
  in Settings".
- **New users** pick a school at sign-up (`explicit`) or "Decide later"; their
  first visit to `/zakat` then opens the setup step with all five schools.
  "Skip for now" saves Contemporary as `skipped_default`.

## 13. Data model

All tables are new; no Sure table or column is altered. Foreign keys to Sure
tables cascade on delete (category and tag markers nullify).

| Table | Holds |
|---|---|
| `zakat_profiles` | The user's madhab, overrides and how it was chosen |
| `zakat_account_settings` | Per-account treatment and ownership share |
| `zakat_metal_prices` | Gold and silver prices (live, reference, manual) with their provenance |
| `zakat_snapshots` | The last result per profile, for "what changed" |
| `zakat_payments` | Zakat payments the user records (date, amount, recipient category) |
| `zakat_harvests` | Crops for zakat in kind |
| `zakat_livestock_herds` | Herds for zakat in kind |
| `zakat_metal_holdings` | Gold and silver by weight (metal, grams, purity, purpose, date acquired, name) |
| enum `zakat_recipient_category` | The eight categories of recipients |

## 14. QA demo and expected values

```sh
ZAKAT_QA_PASSWORD='choose-a-password' bin/rails zakat:qa_demo
```

Idempotent; refuses to run in production. Creates two families
(`[Zakat QA] Family A/B`) and four users on `example.test`, with gold at 100/g
and silver at 1/g from 2024-01-01 (family prices, so no shared data is
written) and balances from 2025-06-01. Open each page with
`?as_of=2026-12-01`.

| User | Madhab | Records | Expected on 2026-12-01 | Why |
|---|---|---|---|---|
| `zakat-qa-main@example.test` | Contemporary | 10,000 cash; 100 paid on 2026-06-10; 1,000 kg rain-fed wheat; 45 grazing sheep | Due **250**, paid 100, outstanding **150**; wheat 100 kg; sheep 1 | Above the 8,500 gold nisab for a full lunar hawl |
| `zakat-qa-partner@example.test` | Maliki | 4,999.99 cash | **Below nisab** | Under the 8,500 gold nisab |
| `zakat-qa-debts@example.test` | Hanafi | 10,000 cash; card owing 2,000; 50% of a 20,000 joint account | Zakatable **18,000**, due **450** | Hanafi deducts debts; nisab is the lower (silver) |
| `zakat-qa-shared@example.test` | Contemporary | 50% of the joint account | Zakatable **10,000**, due **250** | Ownership share, never counted twice |

## 15. Running locally

With Docker Desktop and VS Code (Dev Containers extension):

```sh
git clone -b feature/zakat https://github.com/mahmoudazeezeh/sure.git
cd sure
# create .env.local with the keys (below), then in VS Code: "Reopen in Container"
bin/setup
bin/dev                                   # http://localhost:3000
bin/rails demo_data:default               # user@example.com / Password1!
ZAKAT_QA_PASSWORD='choose-a-password' bin/rails zakat:qa_demo
```

`.env.local` at the project root (read by Rails in development; `.env*` files
are git-ignored):

```
OPENAI_ACCESS_TOKEN=<Gemini API key>
OPENAI_URI_BASE=https://generativelanguage.googleapis.com/v1beta/openai
OPENAI_MODEL=gemini-3.5-flash
GOOGLE_OAUTH_CLIENT_ID=<OAuth client id>.apps.googleusercontent.com
GOOGLE_OAUTH_CLIENT_SECRET=<OAuth client secret>
```

Do not use `compose.example.yml` for this: it pulls the official Sure image,
which does not contain the zakat code. `bin/dev` runs Sidekiq too, which the
price refresh and AI replies need.

`SECRET_KEY_BASE` needs nothing in development (Rails keeps one in
`tmp/local_secret.txt`). It signs sessions and derives the encryption keys, so
in production it must stay secret and must not change once data exists.

## 16. Deploying on Render

`render.yaml` is a Render Blueprint for the free plans:

| Resource | Name | Notes |
|---|---|---|
| Web service (Docker) | `sure-zakat` | Builds the repo's `Dockerfile` from `feature/zakat`; health check `/up` |
| Postgres | `sure-db` | `DATABASE_URL`; the free database expires after 30 days |
| Key Value (Redis) | `sure-redis` | `REDIS_URL`; `noeviction`, internal only |

- **Start command** `bin/render-start`: `rails db:prepare`, then Puma.
- **Memory:** the free plan has 512 MB, too little for Puma and Sidekiq side
  by side, so background jobs run inside Puma: `ACTIVE_JOB_ASYNC=true` switches
  Active Job to the async adapter (`config/initializers/render_async_jobs.rb`;
  everywhere else Sidekiq is unchanged), with `RAILS_MAX_THREADS=2` and
  `WEB_CONCURRENCY=0`.
- **Environment:** `SECRET_KEY_BASE` is generated by Render; `SELF_HOSTED=true`
  (no billing or trial), `ONBOARDING_STATE=open`, the Gemini variables
  (`OPENAI_URI_BASE`, `OPENAI_MODEL`), and three values typed in the dashboard,
  never in the file: `OPENAI_ACCESS_TOKEN`, `GOOGLE_OAUTH_CLIENT_ID`,
  `GOOGLE_OAUTH_CLIENT_SECRET`.
- **Updates:** every push to `feature/zakat` deploys automatically; blueprint
  changes sync, but a variable removed from the file must also be deleted in
  the dashboard.
- **Demo data on Render:** `zakat:qa_demo` refuses production, so the Render
  trial only has `user@example.com` and accounts created through sign-up.

## 17. Tests and checks

Run with `SELF_HOSTED` unset, as in CI:

```sh
bin/rails db:prepare
RAILS_ENV=test bin/rails db:prepare

PARALLEL_WORKERS=1 bin/rails test test/models/zakat test/controllers/zakat \
  test/models/zakat_profile_defaults_test.rb test/controllers/zakat_controller_test.rb \
  test/controllers/api/v1/zakat_controller_test.rb \
  test/models/assistant/function/zakat_tools_test.rb \
  test/lib/tasks/zakat_qa_demo_test.rb test/jobs/zakat_metal_prices_sync_job_test.rb \
  test/models/provider/gold_api_test.rb test/controllers/sessions
bundle exec rspec spec/requests/api/v1/zakat_spec.rb
bin/rubocop
bundle exec erb_lint --lint-all
bin/brakeman --no-pager
```

Coverage includes the calculation matrix (every madhab × nisab, hawl, debts,
jewelry), hawl detection, the Hijri calendar, crops and livestock, prices and
their providers (stubbed), the API, the assistant tools, the QA demo, Google
sign-in, and gold and silver by weight (`test/models/zakat/metal_holdings_test.rb`,
`test/controllers/zakat/metal_holdings_controller_test.rb`). Last full run:
all green, rubocop and erb_lint clean, brakeman 0 warnings, integrity check
PASS.

## 18. Code map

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
| Sign-in | `app/views/sessions/_google_sign_in_fallback.html.erb`, `config/locales/views/sessions/google_sign_in.en.yml` |
| Deploy | `render.yaml`, `bin/render-start`, `config/initializers/render_async_jobs.rb` |
| QA demo | `lib/tasks/zakat.rake` |
| Tests | `test/models/zakat/*`, `test/controllers/zakat*`, `test/controllers/api/v1/zakat_controller_test.rb`, `test/models/assistant/function/zakat_tools_test.rb`, `spec/requests/api/v1/zakat_spec.rb` |
