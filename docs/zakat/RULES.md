# Zakat in Sure: rules, sources and limits

This document is the single reference for the Zakat feature. Every rule the code applies has an
ID (R1, R2, …). The code and the "How we calculated" panel link to these IDs so a user can check
which rule produced a number and where that rule comes from.

The feature gives an **estimate** from the records in Sure. It is not a fatwa.

## This release at a glance

- **Off by default.** Zakat is a religious duty that not every Sure user observes, so each user
  turns it on in **Settings → Preferences → Show Zakat**. Nothing about Zakat appears until they do.
- **One combination of rules.** Where scholars differ, this release supports one choice and says
  so on the settings card and at the top of every explanation:

  | Choice | This release | Basis |
  | --- | --- | --- |
  | Year | **Lunar**, 354 days, Zakat at **2.5%** of the full net zakatable wealth on the assessment date | R1, R1b |
  | Hawl method | **Majority**: net wealth must stay at or above each day's nisab | Mālikī, Shāfiʿī and Ḥanbalī schools (R1c) |
  | Nisab | **Gold**, 85 g × the gold price per gram for that day | AAOIFI Sharīʿah Standard No. 35 (R1a) |

  This is not one whole madhhab: the hawl rule is the majority (jumhūr) view of three schools, and
  the nisab weight follows AAOIFI. The settings card says exactly this rather than naming a single
  school.
- **Deferred, not removed.** A solar year, the Ḥanafī hawl method and a silver nisab are written
  and tested, but switched off in `Zakat::Rules::ENABLED_OPTIONS`. Any attempt to use them raises
  `Zakat::Rules::DisabledOptionError`. Each can be enabled later by adding it to that list. See
  [Future work](#future-work).

## Contents

- [This release at a glance](#this-release-at-a-glance)
- [Terms](#terms)
- [Supported rules](#supported-rules)
- [User settings and their defaults](#user-settings-and-their-defaults)
- [How Sure accounts map to rules](#how-sure-accounts-map-to-rules)
- [Assumptions](#assumptions)
- [Edge cases and how they are handled](#edge-cases-and-how-they-are-handled)
- [Not supported](#not-supported)
- [Future work](#future-work)
- [Sources](#sources)

## Terms

| Term | Meaning in this feature |
| --- | --- |
| Zakat al-mal | The yearly Zakat on wealth. Zakat al-fitr is a separate duty and is not covered. |
| Nisab | The minimum net wealth on which Zakat is due, set by the weight of gold or silver. |
| Hawl | One lunar year of holding wealth at or above nisab. In this feature, 354 days. |
| Zakat anniversary | The one date each year on which the family's Zakat is assessed. |
| Net zakatable wealth | Zakatable assets minus the debts the user's chosen rule allows to be subtracted. |

## Supported rules

### R1. When Zakat is due

Zakat is due on the anniversary date when **net zakatable wealth is at or above nisab** and a
**full hawl** has passed.

- Source: Sunan Abi Dawud 1573 (ʿAlī: nothing is due on gold until it reaches twenty dinars, and
  then half a dinar once a year has passed on it; graded *ṣaḥīḥ* by al-Albānī). Jāmiʿ
  al-Tirmidhī 632 (Ibn ʿUmar: no Zakat on acquired wealth until a year passes over it). The
  version of the Ibn ʿUmar report attributed to the Prophet (Tirmidhī 631) is graded weak; the
  ruling itself is the practice of most jurists, as al-Tirmidhī notes.
- Supporting: Sunan Ibn Mājah 1792 (ʿĀʾishah, same ruling, graded *ḥasan*).

### R1a. Nisab

Nisab is **85 g of gold** times the gold price per gram on the date being checked, in the
currency of the assessment. (595 g of silver is supported in code but not enabled in this release.)
If no gold price is recorded on or before that date, the estimate is **withheld**, and the page
names the missing price and date instead of guessing.

- Source: AAOIFI Sharīʿah Standard No. 35 (Zakah) gives 85 g of pure gold and 595 g of pure
  silver. These figures come from 20 mithqāl × 4.25 g and 200 dirhams × 2.975 g.
- Why gold: one threshold keeps the first release simple and checkable. Some bodies use the
  silver standard instead (it is lower, so more people pay); that is future work. Some scholars
  use slightly different weights, such as 87.48 g; we use the AAOIFI figure and say so on the page.
- Nisab is **dated**: each day is compared with the price of the metal on or before that day,
  not with today's price. This follows the "historical nisab" approach in Abdulkadir et al.
  (2026), which shows that using one present-day nisab for a past year gives wrong results.

### R1b. Rate

- **2.5%** (one fortieth) of the **full** net zakatable wealth on the assessment date, on a lunar
  year. This is the only rate enabled in this release.
- Not enabled yet: **2.577%** for a solar (Gregorian) anniversary. The solar year is about 11 days
  longer, so the rate is scaled by 365.2425 / 354.367.
- Source for 2.5%: Sunan Abi Dawud 1573 (half a dinar on twenty dinars = 1/40).
- Source for 2.577%: the solar-year adjustment (add 11/354 to the rate) accepted by the
  International Islamic Fiqh Academy's Zakat body, as reported by IslamOnline's fiqh council, and
  used by Zakat bodies such as the National Zakat Foundation (UK).

### R1c. Hawl method (user choice)

Wealth can go up and down during the year. Scholars differ on what that does to the hawl. This
release uses the **Majority** method only; the Ḥanafī method is built but not enabled.

| Method | Rule | Who holds it |
| --- | --- | --- |
| **Majority** (enabled) | Net wealth must stay at or above that day's nisab **every day** of the hawl. If it falls below nisab on any day, even by one unit of currency, the hawl stops. A new 354-day hawl starts on the first day it is at or above nisab again. | Mālikī, Shāfiʿī and Ḥanbalī schools, as reported by al-Nawawī in *Fiqh al-Sunnah* (Sabiq). Also the "continuous possession" model of Abdulkadir et al. (2026). |
| **Ḥanafī** (not enabled yet) | Only the **first and last day** of the hawl are checked. A dip below nisab in between does not matter. If net wealth falls to **zero or below**, the hawl stops and starts again. | Abū Ḥanīfah, as reported in *Fiqh al-Sunnah* and in Ḥanafī fatwas (Islamic Portal, Mufti Online). |

Sure keeps a balance for every account for every day, so the Majority method can be checked
exactly, which a simple yearly calculator cannot do. A change in the nisab price can also stop a
Majority hawl if it lifts nisab above the user's wealth (Abdulkadir et al., 2026).

### R2. Cash and bank balances

Cash, current and savings accounts, deposits and money-market balances are zakatable in full.

- Source: consensus; al-Qaraḍāwī, *Fiqh al-Zakāh*, chapter on money; AAOIFI SS 35.

### R3. Gold, silver and jewellery

Gold and silver bullion and coins are zakatable at their value. For women's jewellery worn for
personal use, the user picks:

- **Exempt** (default): the view of the Mālikī, Shāfiʿī and Ḥanbalī schools.
- **Zakatable**: the Ḥanafī view, based on Sunan Abi Dawud 1563 (the woman whose daughter wore two
  heavy gold bangles; graded *ḥasan* by al-Albānī) and Jāmiʿ al-Tirmidhī 637.

In Sure, jewellery and bullion are entered as an "Other asset". See R9.

### R4. Trade goods and crypto held to sell

Goods bought to resell are zakatable at their **market value on the anniversary date**.
Crypto is treated as a trade good by default, because its value is its market price.

- Source: Sunan Abi Dawud 1562 (Samurah ibn Jundub: the Prophet told us to pay charity on what we
  prepare for sale). This report is graded weak by al-Albānī; the ruling is held by the four
  schools and in AAOIFI SS 35, and the hadith is cited as support, not as the only proof.

### R5. Shares and funds

- Held to trade (bought to sell for a gain): zakatable at **full market value**.
- Held long term for dividends: Zakat is on the share of the company's own zakatable assets.
  Sure does not have the company's balance sheet, so the user enters a **percentage** for the
  account (for example 30%). The default is 100%, which is the cautious choice.
- Cash inside an investment account is always zakatable in full (R2).
- Source: AAOIFI SS 35; al-Qaraḍāwī, *Fiqh al-Zakāh*.

### R6. Retirement accounts

Zakat is on the amount the owner **could take out today**, after any early-withdrawal penalty and
tax. The user sets this as a percentage of the balance. The default is 100%, and the page says
that the user may lower it.

- Source: scholars differ here. The "accessible amount" view (pay on what you would receive if
  you cashed out, after penalties, fees and taxes) is described by Zakat Foundation of America
  (zakat.org) and in several fatwas collected by AMJA. Other scholars say Zakat is due on the
  full balance (100%), and some say none is due until the money is received. The percentage lets
  the user follow their own scholar.

### R7. Rental and investment property

The property itself is **exempt**. The rent it earns is zakatable once it is in a bank account,
which Sure already counts under R2.

- Source: al-Qaraḍāwī, *Fiqh al-Zakāh*, chapter on exploited assets (*mustaghallāt*).
- If the user holds a property **to sell** (property trading), they can set the account to
  "Trade goods" and R4 applies.

### R8. Personal-use assets

A home, car and household goods used by the owner are **exempt**.

- Source: Ṣaḥīḥ al-Bukhārī 1463 and 1464 (Abū Hurayrah: a Muslim owes no Zakat on his horse or
  his slave), the basis for exempting goods kept for personal use. Ṣaḥīḥ Muslim has the same
  report in its Book of Zakat.

### R9. Unclassified assets

An "Other asset" is **not counted** until the user says what it is (cash, gold, trade goods,
jewellery and so on). This is our own safety rule: we do not guess.

### R10. Debts

Debts can lower zakatable wealth. The user picks one rule:

| Choice | What is subtracted |
| --- | --- |
| **Twelve months** (default) | Credit cards and other short-term debts in full. For a loan or mortgage, only the payments due in the next 12 months: `min(balance, 12 × monthly payment)`. If Sure does not know the monthly payment, the full balance is used and the page shows a warning. |
| **Full** | All debts in full. |
| **None** | No debts are subtracted. This is the Shāfiʿī view. |

- Source: Muwaṭṭaʾ Mālik, Book of Zakat (ʿUthmān ibn ʿAffān: "This is the month for you to pay
  your Zakat. If you have any debts then pay them off so that you can sort out your wealth and
  take the Zakat from it"), and Mālik's own ruling in the same chapter. The 12-month limit for
  long-term debt is the common practice of modern Zakat bodies and calculators; it is our
  default, not a ruling we claim from a single text.

### R11. Wealth gained during the year

Money that comes in during the hawl (salary, gifts, sales) joins the pool and is assessed on the
one anniversary date. It does not start its own hawl.

- Source: the Ḥanafī position, and the method used by most modern Zakat calculators, which ask
  for one date per year.
- The other view (each new amount has its own hawl; Shāfiʿī and Ḥanbalī on *māl mustafād*) is
  not supported. See [Not supported](#not-supported).

### R12. Zakat already paid

Payments the user records are shown as **paid / remaining** for each year. Paid Zakat is not
subtracted from wealth a second time, because the money has already left the account and Sure's
balances already show that.

## User settings and their defaults

| Setting | Choices in this release | Default |
| --- | --- | --- |
| Show Zakat (per user, Settings → Preferences) | On or Off | **Off** |
| Zakat anniversary date | Any date | None. The user must set one. |
| Calendar | **Lunar (2.5%) only**. Solar (2.577%) is future work. | Lunar |
| Nisab metal | **Gold (85 g) only**. Silver (595 g) is future work. | Gold |
| Hawl method | **Majority only**. Ḥanafī is future work. | Majority |
| Jewellery | Exempt or Zakatable | Exempt |
| Debts | Twelve months, Full or None | Twelve months |
| Gold price per gram | Entered by the user, by date | None. The estimate is withheld until one exists. |
| Treatment per account | See the next table | Auto |

Where a choice remains, the default errs on the side of paying.

## How Sure accounts map to rules

The "Auto" treatment uses this table. The user can change any account.

| Sure account | Default treatment | Counted | Rule |
| --- | --- | --- | --- |
| Depository (checking, savings, CD, money market, HSA) | Cash | 100% | R2 |
| Investment, taxable or freely accessible (brokerage, ISA, TFSA, …) | Investment | 100% of cash, 100% of holdings | R5 |
| Investment, retirement (401k, IRA, RRSP, SIPP, pensions, …) | Retirement | 100%, user may lower | R6 |
| Crypto | Trade goods | 100% | R4 |
| Property held as investment (investment property, commercial, plot, farm land) | Rental | 0% | R7 |
| Property used as a home | Personal use | 0% | R8 |
| Vehicle | Personal use | 0% | R8 |
| Other asset | Not counted until classified | 0% | R9 |
| Credit card | Short-term debt | Subtracted in full | R10 |
| Loan | Long-term debt | 12 months of payments | R10 |
| Other liability | Short-term debt | Subtracted in full | R10 |

## Assumptions

- The lunar year is **354 days**. We do not use moon sighting or a Hijri calendar library.
- All accounts in a Sure family belong to **one Zakat payer**.
- Sure's balances are correct. If an account has no history for part of the year, only the days
  that exist are used, and the page shows a warning.
- On a day with no balance row, the last known balance is used, the same way Sure's balance sheet
  does it.
- Amounts in other currencies are converted to the family currency using the exchange rate of
  **the day being checked**, not today's rate.
- The gold price per gram comes from the user, by date (later, possibly a price provider). It is
  the only outside data used. Without one, the estimate is withheld rather than guessed.
- Zakat results are **not stored**. They are worked out from the records each time the page is
  opened, so they always follow added, edited, deleted and imported entries, including old ones.

## Edge cases and how they are handled

Each case below has a test in `test/models/zakat/`.

| Case | What happens |
| --- | --- |
| Net wealth exactly equal to nisab | Counts as reaching nisab ("at or above"). With gold at $100/g, exactly $8,500 for 354 days gives $212.50 due. |
| The day before the hawl ends | Nothing is due yet; the page shows the projected amount and the days left. |
| Wealth one unit below nisab for one day (for example $8,499) | The hawl breaks. A new 354-day hawl starts on the recovery date. |
| Wealth falls to zero or into debt | The hawl breaks, the same as any day below nisab. |
| Debts larger than assets | Net wealth is negative and shown as such; Zakat is never negative. |
| Gold price rises above the user's wealth for a day | That day's nisab is higher, so the hawl breaks (Abdulkadir et al., 2026). |
| No gold price on or before a date | Tracking stops on that date and the estimate is withheld. The page names the missing price, currency and date. |
| A gold price entered before the period starts | Used until a newer price is entered. |
| A day with no balance or price row | The last known value carries forward, as on Sure's balance sheet. |
| Amounts in another currency | Refused by the calculator; they must be converted at the date being checked first. |
| A hawl ends on the assessment date | Zakat is due on that date, and a new hawl starts the same day. |
| Wealth grows during the year | The rate applies to the full net wealth on the assessment date (R11), not to the starting amount. |
| A caller asks for the solar year, Ḥanafī method or silver nisab | Refused with `Zakat::Rules::DisabledOptionError`. |

## Not supported

These cases are listed on the Zakat page as well.

- Agricultural produce (*ʿushr*), livestock, and buried treasure or mining (*rikāz*).
- Zakat al-fitr.
- A separate hawl for each new amount of money (Shāfiʿī and Ḥanbalī view on *māl mustafād*).
- Business stock valued at cost rather than market value. Only the account balance is used.
- Money owed **to** the user (receivables), unless the user adds it as an Other asset and marks
  it as cash.
- A full look-through of each company's balance sheet for shares. The user enters a percentage
  instead (R5).
- More than one Zakat payer in a family.
- Choosing who receives Zakat (the eight categories in Qurʾān 9:60).

## Future work

- **Other schools of thought.** Let each user choose their madhhab and apply its rules together:
  the Ḥanafī hawl method (built), a silver nisab (built), and the Shāfiʿī view on debts (R10).
  Enabling a built option is a change to `Zakat::Rules::ENABLED_OPTIONS` plus a settings choice.
- **Solar anniversary** at 2.577% (built).
- **Automatic gold and silver prices** from a price provider instead of manual entry.
- **Per-person Zakat** inside one family, for members who pay separately.

## Sources

Hadith references use the numbering on sunnah.com.

1. Sunan Abi Dawud 1573 – https://sunnah.com/abudawud:1573
2. Jāmiʿ al-Tirmidhī 631 and 632 – https://sunnah.com/tirmidhi:632
3. Sunan Ibn Mājah 1792 – https://sunnah.com/ibnmajah:1792
4. Sunan Abi Dawud 1562 – https://sunnah.com/abudawud:1562
5. Sunan Abi Dawud 1563 – https://sunnah.com/abudawud:1563
6. Jāmiʿ al-Tirmidhī 637 – https://sunnah.com/tirmidhi:637
7. Ṣaḥīḥ al-Bukhārī 1463 – https://sunnah.com/bukhari:1463 and 1464 – https://sunnah.com/bukhari:1464
8. Muwaṭṭaʾ Mālik, Book 17 (Zakat) – https://sunnah.com/malik/17
9. Qurʾān 9:60 (the recipients of Zakat).
10. AAOIFI Sharīʿah Standard No. 35, Zakah. Summary: https://islamicmarkets.com/publications/zakah-scope-of-standard
11. Yusuf al-Qaraḍāwī, *Fiqh al-Zakāh* (English translation by Monzer Kahf).
12. Sayyid Sabiq, *Fiqh al-Sunnah*, Zakah, on the hawl – https://www.alim.org/hadith/fiqh-us-sunnah/3/8
13. Ḥanafī position on wealth falling below nisab during the year –
    https://islamqa.org/hanafi/islamicportal/175831/wealth-decreases-to-less-than-nisab-during-the-year/
    and https://islamqa.org/hanafi/muftionline/97748/wealth-decreasing-below-the-amount-of-nisaab/
14. National Zakat Foundation (UK), solar year –
    https://nzf.org.uk/knowledge/can-a-solar-year-be-used-for-zakat-calculation/
15. IslamOnline fiqh, calculating Zakah on the solar calendar –
    https://fiqh.islamonline.net/en/calculating-zakah-on-the-solar-calendar/
16. Zakat Foundation of America, Zakat on 401(k) and IRA –
    https://www.zakat.org/is-zakat-owed-on-401k-plans-and-individual-retirement-accounts-ira
17. AMJA fatwas on Zakat and retirement plans – https://www.amjaonline.org/fatwa/en/23284/zakat-and-the-401k-retirement-plan
18. Abdulkadir, S., Ango, Y. I., Hussaini, A., Aminu, A. H., Garba, A., & Mohammed, R. (2026).
    A Continuous Temporal Compliance Framework for Automated Zakat Eligibility Determination in
    Cooperative Financial Information Systems. *Journal of Computing and Social Informatics*,
    5(2). https://doi.org/10.33736/jcsi.12717.2026
