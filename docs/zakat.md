# Zakat

Sure works out the zakat each user owes on the accounts they can see, from the
balances already in the app. It follows the Shafi'i school by default, and the
Hanafi school is one click away.

Each rule the calculation applies names its sources: fatwas and references from
bodies such as the Palestinian Supreme Fatwa Council, the Jordanian General Iftaa
Department, Egypt's Dar al-Ifta and the International Islamic Fiqh Academy, and the
classical books of each school. Each figure on the page carries the id of its rule
(R1–R27); see Rules and Sources below. Some sources are cited by name and have not
yet been checked against the original text; the Sources section says which. Where
the scholars differ, the app follows the school the user picked and says which
opinion it took.

The app applies these rulings to the user's records; it does not issue new ones.
For a situation the rules below do not cover, the page points the user to a scholar.

The Zakat page opens in Arabic, right to left. The language button switches it to
English.

## What the user sees

The Zakat page (`/zakat`, "Zakat" in the navigation) shows:

- **Result card:** the status (below nisab, hawl running, due, paid, needs a gold price), the
  amount, the hawl dates in Gregorian and Hijri (Umm al-Qura), and how many days are left.
- **Nisab panel:** today's nisab, the gold price behind it, where that price came from, and
  how the user's zakatable wealth compares.
- **Warnings** that need the user's attention, each with a link that fixes it. Examples: no
  gold price yet, a stale price, history that starts inside the hawl, an approximate exchange
  rate.
- **Hawl chart:** zakatable wealth against nisab, day by day, across the hawl.
- **Breakdown:** every account, its category, value, zakatable share and ownership share,
  with the rule applied. Clicking an account changes how it is counted.
- **Month by month:** what zakat would be if the hawl ended at the end of each of the last 12
  months.
- **What changed:** why the answer moved since the last visit (an account, the price, the
  nisab).
- **What if:** extra savings, Gregorian or Hijri year, gold or silver nisab. Nothing is
  saved.
- **Save for your zakat:** creates a savings goal for the remaining amount.

The user can also:

- Switch between Shafi'i and Hanafi for a preview. The saved setting stays as it is.
- Record zakat payments.
- Enter their own gold and silver prices.
- Change their settings (madhab, nisab standard, calendar, hawl start date, retirement
  funds, debt policy, stocks method).

The dashboard shows a short reminder when zakat is due or close. The AI assistant can
answer zakat questions through the `get_zakat` function.

Every figure carries a rule badge (R1–R27). Hovering over a badge shows the rule in the
page's language. The rules are in `config/zakat/rules.yml`.

## How the amount is worked out

Zakat is calculated when the page is read, from the daily `balances` table. Nothing is
stored except settings, prices, payments and snapshots.

1. **Accounts.** The calculation uses the accounts the user can see. Each account counts at
   the user's ownership share (`ownership_pct`), so a shared account is not counted twice.
2. **Classification** (`Zakat::Classifier`). Each account maps to a category from its type and
   subtype. The user can override the category per account:
   - cash and deposits
   - gold and silver, by value or by weight and karat
   - crypto
   - trading shares
   - long-term shares
   - retirement
   - rental property
   - receivables
   - personal-use items
   - debts
3. **Valuation** (`Zakat::Valuation`). This gives the zakatable part of each account's value.
   Examples:
   - Long-term shares count at a zakatable share: 25% by default, or the full value, or
     dividends only.
   - Retirement funds count only if the user turns them on.
   - Personal-use jewelry follows the madhab.
4. **Debts.** Hanafi deducts current debts and the current instalment of long debts (R20).
   Shafi'i does not deduct debts (R21). The interest part of a loan is never deducted
   (R22).
5. **Nisab** (`Zakat::NisabSeries`). Nisab is 85 g of gold (or 595 g of silver) × that day's
   price, in the family currency.
   - The family's own price wins over provider prices on the same day.
   - The last usable price carries forward, so a price that cannot be converted into the
     family currency is skipped.
   - A price older than 7 days gives a warning.
   - With no price at all, the status is "needs a gold price".
6. **Hawl** (`Zakat::HawlEngine`, pure Ruby). This walks the daily wealth and nisab series:
   - **Hanafi (`:endpoints`):** wealth must be at nisab when the year starts and when it
     ends. A dip in between does not matter unless wealth reaches zero. Zakat is due on the
     wealth at the end of the year.
   - **Shafi'i (`:continuous`):** wealth must stay at nisab every day. One day below it
     restarts the year. Zakat is due on the lowest wealth held all year. The rest is
     shown as an optional early payment.
7. **Rate.** 2.5% for a Hijri year of 354 days (R2). 2.577% for a Gregorian year of 365 days
   (R3); see Assumptions for where 2.577% comes from.
8. **Payments** recorded for the hawl reduce what remains.

Results are cached per user. The cache key changes when account data, settings,
payments, prices or the locale change.

## Gold and silver prices

- `Zakat::MetalPriceSyncJob` fetches gold (`GC=F`) and silver (`SI=F`) from the configured
  securities provider. It runs daily from `config/schedule.yml`. Prices are converted from
  USD per troy ounce to USD per gram.
- `bin/rails zakat:backfill_prices DAYS=730` loads history.
- `bin/rails zakat:seed_prices` writes a smooth offline price path (USD) for demos without
  network.
- A user can enter their own price at any time from "Gold and silver prices". This is also
  the fallback when the provider is unavailable.

## Assumptions

These are choices the app makes where the rules leave room, or where the data
cannot say more. Each one is a place a scholar might answer differently.

1. **Balances are what the user owns.** The end-of-day balance of each account, from
   the `balances` table, is taken as the wealth the user held that day. Pending
   transactions and money in transit are not modelled.
2. **History before the first balance is zero.** If an account's records start after
   the hawl would have started, the earlier days count as zero and the page warns
   that the hawl start is an estimate.
3. **Where the hawl starts.** If the user sets a hawl start date, the year is counted
   from its anniversaries. Otherwise the hawl starts on the first day the zakatable
   base reached nisab.
4. **The year is 354 days.** A real Hijri year is 354 or 355 days and depends on the
   moon. The app uses 354 every time (R4).
5. **Where 2.577% comes from.** A solar year is longer than a lunar one, so the rate is
   scaled up: 2.5% × 365.2422 ÷ 354.367 = 2.5767%, rounded to **2.577%**. Rounding the
   year lengths first (365 ÷ 354) gives 2.578%. The app, its tests and this document
   all use 2.577%, the figure Egypt's Dar al-Ifta gives in fatwa 8124.
6. **Nisab weights.** The app uses 85 g of pure gold and 595 g of silver, the figures
   used by the Palestinian and Jordanian fatwa bodies. Some institutions use 87.48 g
   and 612.36 g for the same 20 dinars and 200 dirhams, so their threshold is a
   little higher.
7. **Gold price.** The reference price is the COMEX gold future (`GC=F`) converted to
   USD per gram. The user can enter their own local price, which wins on that day.
   A price older than 7 days gives a warning.
8. **Currencies.** Amounts in other currencies are converted with the exchange rates
   Sure already stores for that day. A missing rate is reported, and a price that
   cannot be converted is skipped in favour of the last usable one.
9. **How the Shafi'i amount is split.** Under the Shafi'i school each sum gets its own
   year from the day it was received. The app does not track every deposit
   separately. It takes the **lowest base held all year**: that part has certainly
   completed its year, so its zakat is **due**. Money that arrived during the year
   has not finished its own year yet. Paying on it now is an **early payment**, which
   is allowed (R25), so the app shows it as optional. This matches the practical
   method in fatwas that tell a salaried person to pick one date and pay on
   everything, treating the newer money as paid early
   ([IslamQA 160574](https://islamqa.info/ar/answers/160574),
   [Ibn Baz 5710](https://binbaz.org.sa/fatwas/5710/كيفية-اخراج-زكاة-المال-من-الراتب-الشهري)).
   It is a design choice, not a ruling stated in this form.
10. **Shafi'i trade goods are simplified.** The relied-upon Shafi'i position checks
   nisab for trade goods at the **end** of the year only, because their value moves
   too much to check every day ([al-Minhaj, chapter on trade zakat](https://islamweb.net/ar/library/content/25/2248/شرط-وجوب-زكاة-التجارة)).
   The app runs one daily chain over the whole base, so under the Shafi'i preset a
   dip in the value of trade goods can restart the year when it would not. Trade
   goods are rare in a personal finance app; a separate chain for them is future
   work.
11. **Long-term shares at 25%.** When the zakatable assets of each company are unknown,
    25% of market value is used as a proxy, as NZF recommends. The user can switch to
    the full value or to dividends only (R13).
12. **One school at a time.** Every rule follows the selected preset. The app does
    not mix rulings from different schools.

## Rules (R1–R27)

Every figure on the page carries one of these ids. The full text, in English and
Arabic, is in `config/zakat/rules.yml`.

| Rule | What it says | Madhab | Status | Sources |
|---|---|---|---|---|
| R1 | **Nisab is 85 g of pure gold (or 595 g of silver).** Wealth is zakatable only when it reaches the value of 85 grams of 24k gold on the day, or 595 grams of silver if the user picks the silver standard. | both | implemented | [IslamQA 327560](https://islamqa.info/ar/answers/327560); Palestinian Supreme Fatwa Council (Nisab of money set by the value of 85 g of gold); Jordanian General Iftaa Department (Zakat calculator, nisab by gold); AAOIFI Shari'ah Standard No. 35 (Zakah) |
| R2 | **Rate is 2.5% for a lunar year.** Zakat on money and trade goods is one quarter of one tenth (2.5%) of the zakatable base when a hijri year has passed. | both | implemented | [Dar al-Ifta (Egypt) 8124](https://www.dar-alifta.org/ar/fatwa/details/19862/); Jordanian General Iftaa Department (Zakat calculator); Sahih al-Bukhari, Book of Zakat |
| R3 | **Rate is 2.577% for a solar year.** When the user counts the year by the gregorian calendar the rate is raised to 2.577% to make up for the eleven extra days. | both | implemented | [Dar al-Ifta (Egypt) 8124](https://www.dar-alifta.org/ar/fatwa/details/19862/); AAOIFI Shari'ah Standard No. 35 (Zakah) |
| R4 | **The hawl is one lunar year (354 days).** Zakat falls due once a full hijri year has passed over wealth at or above nisab. The app counts 354 days; real month lengths and moon sighting are not modelled. | both | approximation | [Ibn Baz, salary zakat](https://binbaz.org.sa/fatwas/17661/كيفية-زكاة-الراتب-الشهري); Sunan Abi Dawud, Book of Zakat (hadith of the passing of the year); Jordanian General Iftaa Department |
| R5 | **Gold, silver and cash are combined to reach nisab (Hanafi).** Under the Hanafi preset gold, silver, cash and trade goods are added together and measured against one nisab. Under the Shafi'i preset gold and silver are not combined; silver is tracked in its own chain against the silver nisab. | both | implemented | Jordanian General Iftaa Department; Al-Qaradawi, Fiqh al-Zakah |
| R6 | **Hanafi hawl looks at the start and end of the year.** Nisab must be held on the first and last day of the hawl. Drops in between are ignored unless the wealth is lost completely, which restarts the year. | Hanafi | implemented | [NZF, passing of a year](https://nzf.org.uk/knowledge/is-there-a-difference-of-opinion-with-regards-to-the-passing-of-a-year/); [Al-Fiqh 'ala al-Madhahib al-Arba'ah](https://shamela.ws/book/9849/552); Jordanian General Iftaa Department; Al-Mawsu'ah al-Fiqhiyyah al-Kuwaitiyyah, entry "Hawl" |
| R7 | **Shafi'i hawl needs nisab for the whole year.** Nisab must be held on every day of the hawl. A day below nisab restarts the year. Zakat is due on the lowest balance held through the year; the rest may be paid early as an optional advance. | Shafi'i | implemented | [NZF, passing of a year](https://nzf.org.uk/knowledge/is-there-a-difference-of-opinion-with-regards-to-the-passing-of-a-year/); [SeekersGuidance, nisab and lunar year](https://seekersguidance.org/articles/zakat-articles/fiqh-zakat-nisab-lunar-year-advance-payments-hashimi/); Jordanian General Iftaa Department; Al-Nawawi, Al-Majmu', Book of Zakat |
| R8 | **Cash and bank deposits are zakatable.** Cash, current and savings accounts and deposits count at their balance. | both | implemented | International Islamic Fiqh Academy; Jordanian General Iftaa Department |
| R9 | **Gold and silver kept as savings are zakatable by value.** Bullion, coins and gold funds count at their market value. | both | implemented | Jordanian General Iftaa Department |
| R10 | **Personal-use jewelry differs by madhab.** Jewelry worn by a woman is zakatable under the Hanafi preset and not zakatable under the Shafi'i preset. Its value is weight x karat / 24 x the gold price. | both | implemented | [SeekersGuidance (Shafi'i)](https://seekersguidance.org/answers/zakat-shafii-fiqh/what-constitutes-the-type-of-jewellery-wearing-that-obviates-the-need-to-pay-zakat-thereon); [IslamicPortal (Hanafi)](https://islamqa.org/hanafi/islamicportal/118223/zakah-on-jewellery/); Jordanian General Iftaa Department (Fatwa 525) |
| R11 | **Crypto counts at market value.** Crypto is treated as a tradeable asset and counted at its market value. Scholars differ on its status. | both | approximation | Jordanian General Iftaa Department; Zakat Foundation of America |
| R12 | **Shares bought to trade count in full.** Shares bought with the intent to sell count at their full market value. | both | implemented | [NZF, stocks and shares](https://nzf.org.uk/knowledge/zakat-on-stocks-and-shares/); International Islamic Fiqh Academy (Resolution 28 (3/4)) |
| R13 | **Long-term shares count by a zakatable share or by dividends.** Shares held for income count by the company's zakatable assets. The user picks a proxy percentage (default 25%), the full value, or dividends only. | both | user_choice | [NZF, stocks and shares](https://nzf.org.uk/knowledge/zakat-on-stocks-and-shares/); [SeekersGuidance, long-term investments](https://seekersguidance.org/answers/hanafi-fiqh/how-is-zakat-calculated-on-long-term-investments/); International Islamic Fiqh Academy (Resolution 28 (3/4)); Zakat Foundation of America |
| R14 | **The intent at purchase decides trade or holding.** Land, shares and goods are trade goods only if they were bought with the intent to sell. | both | user_choice | [IslamQA 26236](https://islamqa.info/ar/answers/26236); Jordanian General Iftaa Department |
| R15 | **Funds count by their zakatable content.** The user sets which percentage of a fund is zakatable. | both | user_choice | AAOIFI Shari'ah Standard No. 35 (Zakah) |
| R16 | **Home, car and personal items are not zakatable.** Things kept for personal use are exempt. | both | implemented | [Zakat Foundation of America](https://zakat.org/is-there-zakat-on-jewelry); [IslamQA 42072](https://islamqa.info/ar/answers/42072); Jordanian General Iftaa Department; Sahih al-Bukhari, Book of Zakat (no zakat on a man's horse or slave) |
| R17 | **Retirement funds are excluded unless the user includes them.** Money the user cannot withdraw is not fully owned. The user may include a retirement account, minus a deduction for tax and penalties. | both | user_choice | [IslamQA 252545](https://islamqa.info/ar/answers/252545); [AMJA](https://www.amjaonline.org/fatwa/en/82414/retirement-funds-and-zakat); Jordanian General Iftaa Department |
| R18 | **Rental property is zakatable on the rent only.** Property let out is not zakatable itself; the rent joins the user's cash. Property bought for sale counts at market value. | both | implemented | International Islamic Fiqh Academy (Resolution on zakat of rented property (1985)) |
| R19 | **Money owed to you depends on how likely it is to come back.** A strong receivable counts every year. A weak one counts only when received; under the Shafi'i preset the zakat of past years is then paid too. | both | implemented | [Ibn Baz 11970](https://binbaz.org.sa/fatwas/11970/حكم-المال-الموخر-وغير-المقبوض-من-المهر); Jordanian General Iftaa Department (Fatwa 2898) |
| R20 | **Hanafi deducts current debts and the current instalment of long debts.** Under the Hanafi preset debts due now (such as a credit card) are deducted in full. For long financing only the current instalment is deducted by default, or twelve months if the user picks that. Interest is never deducted. | Hanafi | implemented | [NZF, deductible debts](https://nzf.org.uk/knowledge/which-debts-can-be-deducted-from-my-zakat-calculation/); [SeekersGuidance, long-term debts](https://seekersguidance.org/answers/hanafi-fiqh/zakat-long-term-debts/); International Islamic Fiqh Academy; Jordanian General Iftaa Department |
| R21 | **Shafi'i does not deduct debts.** Under the Shafi'i preset debts do not reduce the zakatable base. They are shown for information only. | Shafi'i | implemented | Al-Nawawi, Al-Majmu'; Jordanian General Iftaa Department; Al-Nawawi, Al-Majmu', Book of Zakat |
| R22 | **The interest part of a loan is never deducted.** The user enters the principal-only instalment; the app does not separate interest automatically. | Hanafi | user_choice | International Islamic Fiqh Academy |
| R23 | **Debts larger than assets mean no zakat.** The zakatable base never goes below zero. | Hanafi | implemented | Jordanian General Iftaa Department |
| R24 | **A minor's wealth depends on the madhab.** Under the Shafi'i preset a minor's wealth is zakatable and the guardian pays it. Under the Hanafi preset it is not zakatable. | both | implemented | Jordanian General Iftaa Department; Al-Nawawi, Al-Majmu', Book of Zakat |
| R25 | **Zakat may be paid early.** Paying before the hawl ends is allowed and counts toward the year it was meant for. | both | implemented | [Ibn Baz 5710](https://binbaz.org.sa/fatwas/5710/كيفية-اخراج-زكاة-المال-من-الراتب-الشهري); Sunan Abi Dawud, Book of Zakat (al-Abbas paying early); Jordanian General Iftaa Department |
| R26 | **Payments already made reduce what remains.** Payments the user records for a hawl are subtracted from what is due for it. Extra paid with that intent counts as an early payment for the next year. | both | implemented | Jordanian General Iftaa Department |
| R27 | **Forgiving a debt is not zakat.** Writing off money someone owes you cannot be counted as zakat. The app does not support recording it as a payment. | both | implemented | [IslamQA 410219](https://islamqa.info/ar/answers/410219); Palestinian Supreme Fatwa Council (Decision 163/2 (2018)) |

## Permissions

- Each user sees their own zakat. The page, the settings and the payments always use
  the signed-in user; a `user_id` in a request is ignored.
- Only accounts the user can open and that count in their finances enter the
  calculation (`Account.accessible_by` and `included_in_finances_for`, same family).
- A shared account counts at the user's share. An account shared in by someone else
  counts as zero until the user sets their share, so a household is not counted
  twice.
- A zakat setting on an account belongs to one user. A read-only collaborator can
  classify their own view of an account without changing the account or anyone
  else's setting.
- Family gold and silver prices can be changed by a family admin only.

## How edits reach the result

Nothing is stored that could go stale. Adding, editing, deleting or importing a
transaction makes Sure rebuild the account's daily balances from the earliest date
affected, and that bumps the family's sync time. The zakat cache key includes that
time, the user's settings, payments, prices and the language, so the next visit
recalculates from the new balances. A change to a transaction from five months ago
can move the hawl start, the nisab check and the amount. While a sync is running the
page says the figures are being updated.

## Adding a rule

1. Add an entry to `config/zakat/rules.yml` with an id, English and Arabic title and
   text, the school it applies to, its status and at least one source.
2. Use the id where the rule applies (a valuation line, a warning or a madhab
   policy).
3. Add a test. `test/models/zakat/rules_test.rb` fails if a rule id used in the code
   is missing from the file, or if a rule has no source or no Arabic text.

## Data model

| Table | Holds |
|---|---|
| `zakat_profiles` | one row per user: madhab, nisab standard, calendar, hawl start date, debt, stocks and retirement settings |
| `zakat_account_settings` | per user and account: category override, ownership %, metal weight and karat, trade intent, zakatable % |
| `zakat_metal_prices` | daily price per gram; `family_id` empty for provider prices, set for a family's own prices |
| `zakat_payments` | zakat paid, with date and amount |
| `zakat_snapshots` | recent results, used to explain what changed (latest 50 kept per user) |
| `zakat_inquiries` | questions sent with "Ask a mufti", with the answer, who answered and when |
| `zakat_muftis` | users who answer those questions |

## Code map

- Models: `app/models/zakat/`
  - `calculator.rb` puts the parts together and returns a `Zakat::Result`.
  - `hawl_engine.rb`, `nisab_series.rb`, `daily_ledger.rb`, `valuation.rb`, `classifier.rb`,
    `madhab/`, `rules.rb`, `snapshot.rb`, `scenarios.rb`.
- Controllers: `app/controllers/zakat_controller.rb` and `app/controllers/zakat/`.
  - Language: `app/controllers/concerns/zakat_locale.rb` (Arabic by default; `?lang=en`
    switches).
- View components: `app/components/zakat/`.
- Views: `app/views/zakat/`.
- Translations: `config/locales/views/zakat/{en,ar}.yml`.
- Assistant function: `app/models/assistant/function/get_zakat.rb`.
- Stimulus: `zakat_hijri_date_controller.js`, `zakat_account_setting_controller.js`.

## Trying it: six edge cases

```sh
bin/rails zakat:scenarios
```

The task creates six households, one per edge case. Each one has its own login
(`scenario1@zakat.local` … `scenario6@zakat.local`, password `Password1!`). Amounts
are in shekels with gold at ₪388.85/g, so nisab is ₪33,052.25. Running the task again
rebuilds them.

| # | Case | Hanafi | Shafi'i |
|---|---|---|---|
| 1 | Wealth dips below nisab mid-year, then recovers | ₪1,250 due | year restarts from the recovery |
| 2 | Wealth reaches zero mid-year | year restarts | year restarts |
| 3 | Wealth grows from 40,000 to 60,000 mid-year | ₪1,500 due | ₪1,000 due + ₪500 optional |
| 4 | Gold price rises and pushes nisab above wealth | ₪875 due | year restarts |
| 5 | A credit card debt pulls wealth below nisab | no zakat | ₪1,250 due |
| 6 | Same as 3 with a Gregorian year | ₪1,546.20 due (2.577%) | ₪1,030.80 due + ₪515.40 optional |

Use the madhab switch on the page to compare the two answers for the same household.

## Edge-case coverage

The team listed 51 edge cases (E1–E51) while researching. Each row says what the app actually does and which rule from the Rules table covers it; "—" marks behaviour that is technical rather than a ruling.

✅ 42 handled · 🟡 7 handled with a stated limit · ❌ 2 not handled.

**Hawl and nisab**

| # | Case | What the app does | Rule | Status |
|---|---|---|---|---|
| E1 | Wealth never reaches nisab | Below nisab; no hawl starts. The page shows how far below. | R1 | ✅ |
| E2 | Wealth reaches nisab for the first time mid-year | The hawl starts on the first day the base reaches nisab; the due date is shown. | R1, R4 | ✅ |
| E3 | Wealth dips below nisab mid-year, then recovers | Hanafi: the dip is ignored. Shafi'i: the hawl restarts from the recovery. Scenario 1. | R6, R7 | ✅ |
| E4 | Zakatable wealth reaches zero mid-year | The hawl restarts under both presets. Scenario 2. | R6, R7 | ✅ |
| E5 | New money arrives during the year | Hanafi: joins the year. Shafi'i: due on the lowest base; the rest is an optional early payment. Scenario 3. | R6, R7, R25 | ✅ |
| E6 | Existing money grows with profit | The growth is in the daily balance and follows the same year. | R6, R7 | ✅ |
| E7 | The gold price moves nisab during the year | Nisab is checked against each day's price. Scenario 4. | R1, R6, R7 | ✅ |
| E8 | Wealth equals nisab exactly | Zakat is due (at or above nisab). | R1 | ✅ |
| E9 | Length of the Hijri year | Fixed at 354 days; moon sighting is not modelled. | R4 | 🟡 |
| E10 | Counting by the Gregorian year | 365 days at 2.577%. Scenario 6. | R3 | ✅ |
| E11 | More than one year passed without paying | Only the latest completed hawl and the current one are calculated; older years can be recorded by hand. | R26 | 🟡 |
| E12 | The hawl has not finished | Shows the zakat expected at the end of the hawl and the days left. | R4, R25 | ✅ |

**Data and updates**

| # | Case | What the app does | Rule | Status |
|---|---|---|---|---|
| E13 | A past transaction is edited | Balances are rebuilt and the result recalculates on the next visit. | — | ✅ |
| E14 | Old transactions are imported | Same as E13: imports go through the same sync. | — | ✅ |
| E15 | A transaction or a whole account is deleted | Its effect disappears; no totals are stored. | — | ✅ |
| E16 | An account's history starts inside the hawl | Earlier days count as zero and the page warns that the hawl start is estimated. | — | ✅ |
| E17 | A sync is still running | The page warns that figures are being updated. | — | ✅ |
| E18 | Future-dated transactions | Not counted before their date. | — | ✅ |
| E19 | Accounts valued only by valuation (property, vehicle) | The latest valuation before the date is used. | R16 | ✅ |

**Currencies**

| # | Case | What the app does | Rule | Status |
|---|---|---|---|---|
| E20 | Accounts in several currencies | Converted at each day's stored rate; a missing rate is flagged. | R1 | ✅ |
| E21 | Gold price entered in another currency | Converted the same way; a price that cannot be converted is skipped for the last usable one. | R1 | ✅ |

**Assets**

| # | Case | What the app does | Rule | Status |
|---|---|---|---|---|
| E22 | Investment account with cash and holdings | Cash counts in full; holdings follow trading or long-term. | R8, R12, R13 | ✅ |
| E23 | Retirement accounts | Excluded unless the user includes them, after a penalty and tax percentage. | R17 | ✅ |
| E24 | HSA account | Counted as cash by default; the user can reclassify it as retirement. | R17 | 🟡 |
| E25 | Crypto wallet or exchange | Counted at full market value. | R11 | ✅ |
| E26 | Property: home, rental, land or commercial | Home and rental are exempt (rent counts as cash); land is exempt unless marked for sale. | R14, R16, R18 | ✅ |
| E27 | Car | Exempt unless marked for sale. | R14, R16 | ✅ |
| E28 | Other asset not classified | Left out with a warning until the user picks a category. | — | ✅ |
| E29 | Jewelry for personal use | Valued by weight and karat; counted under Hanafi, not under Shafi'i. | R10 | ✅ |
| E30 | Account excluded from reports | Still counted toward zakat (test T17). The user can exclude an account from zakat by hand, with a reason. | — | ✅ |
| E31 | Overdrawn bank account | The negative balance stays on the cash line and is netted against the user's other cash in both schools. Strictly, under Shafi'i it is a debt and should not reduce the base. | R8, R20, R21 | 🟡 |
| E32 | Bank interest received | Not separated: interest stays in the balance and no amount to give away is shown. | — | ❌ |

**Debts**

| # | Case | What the app does | Rule | Status |
|---|---|---|---|---|
| E33 | Credit card | Hanafi deducts the full balance; Shafi'i deducts nothing. Scenario 5. | R20, R21 | ✅ |
| E34 | Mortgage or long loan | Hanafi deducts the current instalment (or 12, by choice), principal only; Shafi'i deducts nothing. | R20, R22 | ✅ |
| E35 | Debts larger than assets | Hanafi base floors at zero: no zakat. | R23 | ✅ |
| E36 | Money lent to someone | Strong: counts every year. Weak: left out until received. | R19 | ✅ |

**Ownership and permissions**

| # | Case | What the app does | Rule | Status |
|---|---|---|---|---|
| E37 | Account shared between family members | Each user counts their own share; a shared-in account counts zero until the share is set. | — | ✅ |
| E38 | A family member without access to an account | The account never appears in their result. | — | ✅ |
| E39 | Admin user | Same rule: only accounts the admin can open. | — | ✅ |

**Payments**

| # | Case | What the app does | Rule | Status |
|---|---|---|---|---|
| E40 | The user has paid | Recorded payments reduce what remains; status becomes paid. | R26 | ✅ |
| E41 | Paying part early | Allowed; counted toward the year it was meant for. | R25 | ✅ |
| E42 | The zakat payment lowers the balance after the due date | The finished hawl is judged on its own days; the later payment does not change it. | R6, R7 | ✅ |

**Cases from official sources**

| # | Case | What the app does | Rule | Status |
|---|---|---|---|---|
| E43 | Account owned by a minor | Flag on the account: counted under Shafi'i, not under Hanafi. | R24 | ✅ |
| E44 | Undivided inheritance | No category of its own; the user can exclude it with a reason. | — | 🟡 |
| E45 | A gift intended but not yet handed over | Still the user's money and counted. | — | ✅ |
| E46 | Investment funds and sukuk | Counted like long-term shares, or at a zakatable percentage the user enters. | R15 | 🟡 |
| E47 | Gold kept as savings, or forbidden jewelry | Counted under both presets. | R9 | ✅ |
| E48 | Land: inherited, bought to live on then sold, or to keep value | Exempt by default; counts in full once marked for sale. | R14 | 🟡 |
| E49 | Counting a forgiven debt as zakat | Not possible: payments record money given, not debts written off. | R27 | ✅ |
| E50 | A weak debt is repaid (Shafi'i) | Counted from when it is received; zakat for the past years is not worked out. | R19 | ❌ |
| E51 | Long-term shares, dividends only | The shares are left out; dividends received count with cash. | R13 | ✅ |


## Tests

```sh
bin/rails test test/models/zakat test/controllers/zakat_controller_test.rb test/controllers/zakat test/models/assistant/function/get_zakat_test.rb
```

The hawl engine is tested with plain arrays: dips, zero, growth, price moves, anchors
and missing history. The other tests cover:

- valuation and classification
- the calculator end to end
- that every rule has English and Arabic text
- prices, the provider sync and currency fallback
- snapshots
- every controller, including tenancy

## Sources

Official bodies come first. Secondary summaries are used where they explain a
contemporary question (shares, pensions) more clearly. Where a source below has no
link, it is cited by name in `config/zakat/rules.yml`.

**Official fatwa bodies**
- Palestinian Supreme Fatwa Council: nisab by the value of 85 g of gold; decision
  163/2 (2018), forgiving a debt is not zakat.
- Jordanian General Iftaa Department: nisab, rate, hawl, adding money received during
  the year (fatwa 2951), weak debts (fatwa 2898).
- Dar al-Ifta al-Misriyyah: [solar-year rate of 2.577% (fatwa 8124)](https://www.dar-alifta.org/ar/fatwa/details/19862/).
- International Islamic Fiqh Academy: shares and funds (resolution 28), rental
  property (2nd session, 1985).
- AAOIFI Shari'ah Standard No. 35 (Zakah), cited through secondary summaries. R1
  and R3 also have a direct source; R15 (funds) rests on it alone.

**Not yet checked against the original text:** Palestinian Supreme Fatwa Council
decision 163/2 (2018) (R27); Jordanian General Iftaa Department fatwas 525 (R10),
2898 (R19) and 2951 (money received during the year); AAOIFI Standard No. 35. The
rulings themselves are also given by linked sources (R27: IslamQA 410219; R10:
SeekersGuidance and IslamicPortal; R19: Ibn Baz 11970), but these decision numbers
should be confirmed before relying on them. Checked: Dar al-Ifta fatwa 8124 (linked)
and the International Islamic Fiqh Academy resolutions on shares (28) and rental
property (1985).

**Classical references**
- Sahih al-Bukhari and Sunan Abi Dawud, Book of Zakat (rate, passing of the year,
  paying early).
- Al-Nawawi, *Al-Majmu'*: Shafi'i positions on hawl and debts.
- Al-Mawsu'ah al-Fiqhiyyah al-Kuwaitiyyah, entry "Hawl".
- [Al-Fiqh 'ala al-Madhahib al-Arba'ah](https://shamela.ws/book/9849/552): how each school treats money received during the year.

**Fatwas and guidance used for specific rules**
- Nisab of 85 g of pure gold: [IslamQA 327560](https://islamqa.info/ar/answers/327560); the 87.48 g / 612.36 g reading: [ISB](https://isb.org/zakat_calc.html).
- Hawl and salaries: [Ibn Baz 17661](https://binbaz.org.sa/fatwas/17661/كيفية-زكاة-الراتب-الشهري), [Ibn Baz 5710](https://binbaz.org.sa/fatwas/5710/كيفية-اخراج-زكاة-المال-من-الراتب-الشهري), [IslamQA 160574](https://islamqa.info/ar/answers/160574).
- Nisab during the year (Hanafi and Shafi'i): [NZF](https://nzf.org.uk/knowledge/is-there-a-difference-of-opinion-with-regards-to-the-passing-of-a-year/), [SeekersGuidance](https://seekersguidance.org/articles/zakat-articles/fiqh-zakat-nisab-lunar-year-advance-payments-hashimi/).
- Debts: [NZF, deductible debts](https://nzf.org.uk/knowledge/which-debts-can-be-deducted-from-my-zakat-calculation/), [SeekersGuidance, long-term debts](https://seekersguidance.org/answers/hanafi-fiqh/zakat-long-term-debts/).
- Shares and the 25% proxy: [NZF, stocks and shares](https://nzf.org.uk/knowledge/zakat-on-stocks-and-shares/), [SeekersGuidance](https://seekersguidance.org/answers/hanafi-fiqh/how-is-zakat-calculated-on-long-term-investments/).
- Retirement funds: [IslamQA 252545](https://islamqa.info/ar/answers/252545), [AMJA](https://www.amjaonline.org/fatwa/en/82414/retirement-funds-and-zakat), [Zakat Foundation of America](https://www.zakat.org/resource-center/zakat-business) (due when the money is received), [SeekersGuidance calculator notes](https://seekersguidance.org/zakatcalculator/) (due once accessible, for past years too).
- Shares at full value, the alternative to the 25% proxy: [Zakat Foundation of America](https://www.zakat.org/resource-center/zakat-business).
- Personal-use jewelry: [Zakat Foundation of America](https://zakat.org/is-there-zakat-on-jewelry), [SeekersGuidance (Shafi'i)](https://seekersguidance.org/answers/zakat-shafii-fiqh/what-constitutes-the-type-of-jewellery-wearing-that-obviates-the-need-to-pay-zakat-thereon), [IslamicPortal (Hanafi)](https://islamqa.org/hanafi/islamicportal/118223/zakah-on-jewellery/).
- Trade goods valued at selling price: [IslamQA 26236](https://islamqa.info/ar/answers/26236).
- Money owed to the user: [Ibn Baz 11970](https://binbaz.org.sa/fatwas/11970/حكم-المال-الموخر-وغير-المقبوض-من-المهر).
- Forgiving a debt is not zakat: [IslamQA 410219](https://islamqa.info/ar/answers/410219).

## Limits and cases not supported

The rulings above cover the cases listed in Rules. These cases are not supported.
For them, and for any question the rules do not answer, the app sends the user
to an official fatwa body instead of answering on its own:

- The zakat page shows an "Ask an official fatwa body" card under its limits.
- The "Ask about zakat" page shows the same card when no rule matches.
- The assistant's `search_zakat_rules` function returns the bodies with every
  answer and is told to give them when nothing matches.
- The same card links to "Ask a mufti", prefilled with the question.

- "Ask a mufti" (`/zakat/inquiries`) lets the user send the question in their own
  words. A user with a `Zakat::Mufti` record answers it on `/zakat/mufti_inquiries`,
  and the answer appears on the user's page with the mufti's name and date. The
  mufti sees the question text and the asker's first name only, never accounts or
  figures, and the form says so. `bin/rails zakat:scenarios` creates a demo mufti,
  `mufti@zakat.local` (password `Password1!`).

The bodies, their question pages and phone numbers are listed in
`config/zakat/fatwa_bodies.yml` (`Zakat::FatwaBodies`): the Palestinian Dar
al-Ifta (question form) and the Jordanian General Iftaa' Department (question
form and fatwa by phone).

**Schools**
- Only the Shafi'i and Hanafi schools are available. The Maliki and Hanbali schools
  are not modelled, and rulings from different schools are never mixed.

**Kinds of wealth**
- Crops and fruit (zakat al-zuru' wal-thimar) and livestock (al-an'am) are not
  covered. A personal finance app holds no harvest or herd records.
- Minerals, buried treasure (rikaz) and zakat al-fitr are not covered.
- Business zakat is only approximate. Trade goods count at the value the user
  enters, and shop equipment can be marked exempt. A full business balance sheet
  (inventory at selling price, receivables, short-term liabilities, partners'
  shares) is not built. Under the Shafi'i preset, trade goods follow the daily
  nisab check rather than the year-end check (see Assumptions).
- Interest purification is not included. Interest received is not separated out
  and no amount to give away is shown.

**Debts and receivables**
- A weak or doubtful debt owed to the user is left out until it is received. When it
  comes back, the zakat the Shafi'i school asks for the past years is not worked
  out.
- Earlier years of unpaid zakat are not calculated. Only the latest completed hawl
  and the current one are shown, and payments for older years can only be recorded
  by hand.
- Forgiving a debt cannot be recorded as a zakat payment.
- An overdrawn bank account stays on the cash line, so its negative balance is netted
  against the user's other cash under both presets. Under the Shafi'i school an
  overdraft is a debt and should not reduce the base (R21); separating it is future
  work (E31).

**Data and money**
- Amounts in several currencies are converted with the rates Sure has stored. When a
  day has no rate, the nearest earlier rate is used and the page warns that the
  conversion is approximate.
- Pending transactions and money in transit are not counted until they settle.
- An undivided inheritance, property held in trust and money frozen by a bank have
  no category of their own. The user can exclude such an account and give the
  reason.

**Calendar**
- The hawl is a fixed 354 days. Real month lengths and moon sighting are not
  modelled.
