# Zakat: rules, sources, assumptions and known limits

This is the summary for reviewers. The full technical reference is
[`zakat.md`](zakat.md); how the feature was integrated into Sure is in
[`zakat_integration.md`](zakat_integration.md). Every figure is computed on
request from the user's balances; nothing calculated is stored.

> These figures help the user; they are not a fatwa. Rulings marked
> "needs verification", and any case the user is unsure of, should go to a
> scholar they trust. The app says this on every zakat screen.

## 1. Rules implemented

The rule catalog is data, not code: `config/zakat/rules.yml` (26 topics, 48
rulings, each with an id such as `HAWL-HNF`, the schools that hold it and its
sources) and `config/zakat/profiles.yml` (five profiles). `Zakat::Rulebook`
loads both; tests check every ruling has at least one source and every
profile answers every topic.

### Profiles (madhabs)

| Profile | Nisab | Hawl | Debts | Women's jewelry |
|---|---|---|---|---|
| **Contemporary** (default; IIFA, AAOIFI, Kuwait Zakat House) | Gold, 85 g | Nisab must hold the whole lunar year | Deduct only what falls due within 12 months | Zakatable |
| Hanafi | Lower of gold (87.48 g) and silver (612.36 g) | Only the start and end of the year count | Deducted | Zakatable |
| Maliki | Gold 85 g / silver 595 g | Nisab must hold the whole year | Reduce monetary wealth only | Exempt (personal use) |
| Shafi'i | Gold 85 g / silver 595 g | Nisab must hold the whole year | Not deducted | Exempt (personal use) |
| Hanbali | Gold 85 g / silver 595 g | Nisab must hold the whole year | Deducted | Exempt (personal use) |

The madhab is chosen at sign-up ("Decide later" keeps Contemporary) and can
be changed any time in Zakat settings. Individual rulings can be overridden in
Settings → "Rules".

### How the amount is calculated

1. **Accounts that count:** the user's own accounts and shared accounts they
   are part of, at their ownership share, so one balance is never counted twice
   in a family.
2. **Daily wealth:** each day's balance (last known balance carried forward),
   converted to the family currency with that day's exchange rate.
3. **Treatment per account** (inferred from the account type, editable):
   cash, bullion and gold funds, trading shares, crypto and collectible debts
   at 100%; long-term shares at the zakatable-assets proxy (30%, IIFA 121) or
   full market value; retirement savings in full, at the accessible share, or
   not until received; property depends on its purpose; jewelry per madhab;
   debts deducted per madhab.
4. **Nisab:** price per gram × grams for the profile. The price for a date is
   the latest price **on or before** that date, never a later one.
5. **Hawl:** starts the day wealth reaches the nisab and completes on the same
   Hijri date a year later (354–355 days). For the majority a dip below the
   nisab restarts it; for Hanafis only the start and end count.
6. **Amount due:** 2.5% of zakatable wealth on the due date (2.5775% if a
   solar year is used). Payments settle the oldest unpaid year first; unpaid
   zakat from an earlier year is a debt against the next year.
7. **In kind:** crops at 10% rain-fed, 5% irrigated at cost, 7.5% mixed, with
   each madhab's nisab (five awsuq) and list of crops; livestock on the
   classical sheep, cattle and camel schedules.
8. **Gold and silver entered by weight** ("Gold and silver" on the zakat
   page): grams × purity (24k = 99.9%, 21k = 87.5%, sterling = 92.5%, …) ×
   that day's price per gram of pure metal. Bars and coins held as savings
   count in full; jewelry follows the madhab's jewelry ruling (zakatable for
   Hanafis, exempt for the majority). The amount is added to the account
   balances every day, so it counts toward the nisab and the hawl.

### Gold and silver prices

- **Live:** gold-api.com spot price, refreshed every 5 minutes and by the
  "Refresh prices" button.
- **History:** Frankfurter (XAU/XAG daily reference rates, keyless).
- **Manual:** a family can enter its own price for a date.
- Conversion: price per gram = price per troy ounce ÷ 31.1034768, kept with
  BigDecimal to 6 decimals. Each stored price keeps the original ounce price,
  purity, provider time and fetch time.
- With no price for a date the page says **"Calculation pending"**; it never
  shows a zero amount.

## 2. Sources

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
  al-Qaradawi's *Fiqh al-Zakah* on the nisab, SeekersGuidance on the
  Hanafi nisab.
- **Price data:** Frankfurter (https://frankfurter.dev) and gold-api.com.

## 3. Assumptions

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
- **Zakat paid** comes from payments the user records on the zakat page
  ("Record a payment"). Transactions are no longer matched by category or tag:
  that setting was removed so ordinary income such as salary can never count
  as zakat paid.
- Nisab weights and percentages are the madhab's defaults (85 g / 595 g,
  Hanafi 87.48 g / 612.36 g, 30% long-term shares); they are not editable in
  the settings page.
- History goes back at most three years and a month. A hawl that started
  before the first recorded balance cannot be detected.
- Spot prices are per troy ounce of pure (24k) metal.
- Gold or silver entered without a date acquired is treated as owned for the
  whole look-back (three years and a month), so earlier unpaid years show up.
  A date acquired starts counting it from that day. The weight and purity are
  the user's own figures; making charges and gemstones are not valued.

## 4. Known limits

- **Not supported:** business inventory valuation and a company's own zakat;
  look-through of each fund's zakatable assets (the proxy is used); zakat
  al-fitr; rikaz, mining and honey; wealth held for an orphan or minor.
- **Hanafi camel schedule above 120** (where the count restarts) uses the
  majority schedule instead.
- **Advance payment (ta'jil)** is recorded as a payment but not allocated to a
  future year beyond the running hawl.
- **Prices:** depend on two free providers. If both fail, the page shows
  "Calculation pending" or the last stored price with its date. Frankfurter
  publishes on banking days only, so weekends use the previous day.
- **Rulings marked "needs verification"** are disputed within a school; the
  interface flags them.
- **The Madhab lens comparison page was removed** from the web interface; the
  comparison is still available through the API (`GET /api/v1/zakat/lens`) and
  the AI assistant.
- **Preview feature:** zakat pages require Sure's preview features to be
  turned on for the user.
- **Interface language:** English only (Arabic wording is kept in the rule
  file as reference data).
- **AI assistant:** answers come from the same calculation through tools
  (`get_zakat`, `explain_zakat_rule`, `compare_zakat_madhabs`,
  `simulate_zakat`); the model can still word things imperfectly and is not a
  scholar.
