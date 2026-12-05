# Zakatable and non-zakatable assets

Which assets count toward zakah, which don't, and which need review, following Islamweb's rulings. Each row links the fatwa it comes from. The rulings and sources are taken from [MERGED_FINDINGS.md](MERGED_FINDINGS.md), where every link was checked on 2026-12-04. Arabic fatwas are marked **[AR]**.

The "Sure account type" column names the account type the asset usually sits in (`Accountable::TYPES`, `app/models/concerns/accountable.rb`). Sure can't tell intention on its own: an `Investment` account may hold trading shares, long-term shares or a pension, and a `Property` may be a home or land for resale, so the user has to tag those accounts.

Cash, gold, silver and trade goods are added together to reach one nisab: cash, gold and silver ([en/401332](https://www.islamweb.net/en/fatwa/401332/), [en/81848](https://www.islamweb.net/en/fatwa/81848/)); trade goods, including shares held for trading, with cash ([[AR] 331138](https://www.islamweb.net/ar/fatwa/331138/), [[AR] 484021](https://www.islamweb.net/ar/fatwa/484021/), [[AR] 140040](https://www.islamweb.net/ar/fatwa/140040/)). The rate is 2.5% of the whole net amount, not just the part above nisab ([en/470932](https://www.islamweb.net/en/fatwa/470932/)).

## Zakatable

| Asset | Sure account type | What counts | Source |
|---|---|---|---|
| Bank balances and cash | `Depository`, brokerage cash | The full balance, minus any interest it includes | [en/401332](https://www.islamweb.net/en/fatwa/401332/), [en/89755](https://www.islamweb.net/en/fatwa/89755/) |
| Gold and silver kept as savings | `OtherAsset` or holdings | Pure grams = grams × karat ÷ 24 | [en/401332](https://www.islamweb.net/en/fatwa/401332/) |
| Shares held for trading | `Investment` | Market value | [en/20049](https://www.islamweb.net/en/fatwa/20049/), [en/84386](https://www.islamweb.net/en/fatwa/84386/) |
| Shares held long-term in a company whose assets are fixed | `Investment` | Dividends only | [en/142781](https://www.islamweb.net/en/fatwa/142781/) |
| Mutual funds | `Investment` | Market value | [en/101614](https://www.islamweb.net/en/fatwa/101614/) |
| Funds involved in riba | `Investment` | Capital and lawful profit only | [en/101882](https://www.islamweb.net/en/fatwa/101882/) |
| Land bought with a firm intention to resell | `Property` | Market value | [en/344731](https://www.islamweb.net/en/fatwa/344731/) |
| Money owed to you by a debtor who is able and willing to pay | None (user enters it) | The full amount, every year | [en/82524](https://www.islamweb.net/en/fatwa/82524/), [[AR] 860](https://www.islamweb.net/ar/fatwa/860/) |
| Money owed to you by a debtor who is insolvent or delaying | None (user enters it) | One year's zakah, once the money comes back. Deferring until receipt is also allowed | [[AR] 2861](https://www.islamweb.net/ar/fatwa/2861/), [en/424828](https://www.islamweb.net/en/fatwa/424828/) |

## Not zakatable

| Asset | Sure account type | Note | Source |
|---|---|---|---|
| Your own home | `Property` | No zakah. Never offset debt against it | [en/344731](https://www.islamweb.net/en/fatwa/344731/), [en/87557](https://www.islamweb.net/en/fatwa/87557/) |
| A car you need | `Vehicle` | Never offset debt against it. The fatwa covers the debt offset, not zakah on the car itself | [en/87557](https://www.islamweb.net/en/fatwa/87557/) |
| Land bought without a firm intention to resell | `Property` | No zakah | [en/344731](https://www.islamweb.net/en/fatwa/344731/) |
| Women's jewelry that is worn | `OtherAsset` | No zakah (majority view). Paying anyway as a precaution is recommended | [en/516292](https://www.islamweb.net/en/fatwa/516292/) |
| Interest you earned | Inside `Depository` and `Investment` balances | Not zakah. All of it must be given away; show it as a separate amount | [en/89755](https://www.islamweb.net/en/fatwa/89755/) |
| Market value of long-term shares in a company whose assets are fixed | `Investment` | Only the dividends count (see above) | [en/142781](https://www.islamweb.net/en/fatwa/142781/) |

## Needs review

| Asset | Sure account type | Why | Source |
|---|---|---|---|
| Pensions and 401(k) | `Investment` | Depends on the contract and whether the money can be accessed | [en/381421](https://www.islamweb.net/en/fatwa/381421/), [en/83679](https://www.islamweb.net/en/fatwa/83679/), [en/338818](https://www.islamweb.net/en/fatwa/338818/), [en/88934](https://www.islamweb.net/en/fatwa/88934/) |
| Crypto | `Crypto` | No ruling. Islamweb advises against dealing in it and cites a fiqh council calling for more study. Treating it like cash is not Islamweb's position | [en/525448](https://www.islamweb.net/en/fatwa/525448/), [[AR] 441481](https://www.islamweb.net/ar/fatwa/441481/) |
| Jewelry worn only on special occasions | `OtherAsset` | This fatwa says zakah is due, which conflicts with en/516292 | [en/89106](https://www.islamweb.net/en/fatwa/89106/) |

## Debts you owe (deducted, not assets)

These sit in `CreditCard`, `Loan` and `OtherLiability` accounts.

| Debt | Rule | Source |
|---|---|---|
| Debts you owe, due or deferred | Deducted, but first set against surplus non-zakatable assets; only the uncovered part reduces your wealth (the Maliki view Islamweb adopts) | [en/298531](https://www.islamweb.net/en/fatwa/298531/), [en/116828](https://www.islamweb.net/en/fatwa/116828/), [en/350707](https://www.islamweb.net/en/fatwa/350707/) |
| Interest you owe | Not deducted (the safer course) | [[AR] 137557](https://www.islamweb.net/ar/fatwa/137557/) |

## Decisions

Decided on 2026-12-04.

### Hawl

- The user isn't asked for a Hijri date. The app finds the first date the user's net zakatable wealth reached nisab, using the dates it already has for each account.
- Balance history can't be trusted on its own. An account counts as 0 before its first balance row, opening balances default to two years back, and the history can use a future exchange rate (see "Hawl from balance history is unreliable" in [MERGED_FINDINGS.md](MERGED_FINDINGS.md)). The app therefore shows the date it found, and the user confirms or changes it.
- The app converts that date to Hijri on its own and counts to the Hijri anniversary. A solar year shortchanges the poor ([en/49483](https://www.islamweb.net/en/fatwa/49483/)).
- The Hijri calendar is Umm al-Qura, from a table of month start dates in the code. Dates outside the table are a gap, not a guess.
- When the anniversary month has no day 30, the hawl ends on that month's last day, the 29th. This is an app convention, not a fiqh ruling, and it still needs a scholar's confirmation.
- If net wealth drops below nisab during the year, the hawl breaks and starts again once nisab is reached ([en/151353](https://www.islamweb.net/en/fatwa/151353/), [[AR] 364963](https://www.islamweb.net/ar/fatwa/364963/)).
- A day the app can't value (no metal price, no exchange rate, an account with no history or an unknown kind) can't prove the hawl, so the start date the app proposes comes after it, and the gap is shown. A start date the user enters is trusted on such days; only a drop below nisab that real data shows is reported.
- Money gained during the year is paid with the rest on the anniversary: the user pays on everything held that day ([en/49483](https://www.islamweb.net/en/fatwa/49483/), [[AR] 140040](https://www.islamweb.net/ar/fatwa/140040/)).
- Nisab and wealth are checked on the anniversary, not on the day the user pays. Once the hawl completes, the zakah is a debt ([[AR] 140241](https://www.islamweb.net/ar/fatwa/140241/)), and a late payment never cancels it ([[AR] 288091](https://www.islamweb.net/ar/fatwa/288091/)). A nisab that rises after the anniversary changes nothing.
- Exception for gold held as gold (`savings_gold`): the zakah owed is 2.5% of the grams. If it is paid late in cash, the value uses the gold price on the payment day, not the anniversary ([[AR] 140241](https://www.islamweb.net/ar/fatwa/140241/), following al-Dardir).

### Nisab

- Gold and silver prices are the XAU/XAG exchange rates, per troy ounce (divide by 31.1034768 for grams), converted to the family currency, the same currency the net wealth uses.
- A price may be up to 5 days older than the date (weekends and holidays have none). A price dated after the date is never used.
- The page never fetches prices; a background import downloads the history. A missing price makes the estimate incomplete, never 0, and there is no manual price.
- The nisab is the lower of the two values (see Rulings profiles); both values, the one used, and each price's date are shown.

### Rulings profiles

- The rules come from a profile. The default profile is **Islamweb**, not "Maliki". Islamweb names Imam Malik's view only for debts ([en/298531](https://www.islamweb.net/en/fatwa/298531/)). For combining cash, gold and silver it follows the majority view ([en/401332](https://www.islamweb.net/en/fatwa/401332/)), and it makes its own choice on the nisab ([en/470932](https://www.islamweb.net/en/fatwa/470932/)).
- A new profile, such as one for a madhab, sets its own values for:
  - nisab: gold and silver grams, and which one to use (Islamweb: the lower of 85 g gold and 595 g silver)
  - which assets are zakatable (Islamweb: the tables above)
  - whether worn jewelry is zakatable
  - whether gold, silver, cash and trade goods are combined to reach nisab
  - the debt rule
  - whether the hawl breaks when wealth drops below nisab
- Every ruling in a profile links its source.

### Calculation

- Only zakatable assets are added up (see the tables above). The user's home, the car they need, the market value of long-term shares in companies with fixed assets, and earned interest stay out.
- Debts follow the Maliki rule Islamweb adopts ([en/298531](https://www.islamweb.net/en/fatwa/298531/), [en/116828](https://www.islamweb.net/en/fatwa/116828/)):
  - Debt is first set against surplus assets that aren't zakatable. Only the part they don't cover is deducted.
  - Debt is never set against the user's home or the car they need ([en/87557](https://www.islamweb.net/en/fatwa/87557/)).
  - Due and deferred debts are deducted alike ([en/350707](https://www.islamweb.net/en/fatwa/350707/)).
  - Interest owed is not deducted ([[AR] 137557](https://www.islamweb.net/ar/fatwa/137557/)).
- The net amount after debts decides both whether nisab is reached and when the hawl starts.

```
deductible = max(eligible_debt - surplus_assets, 0)
net        = max(zakatable_total - deductible, 0)
zakah      = net × 2.5%   if the hawl is complete and net >= nisab
```

Otherwise the page shows "below nisab" or "estimate incomplete".

### Report

The page shows a step-by-step report of how the zakah was worked out:

1. Each zakatable asset and its value.
2. The total.
3. The debts, the surplus assets set against them, and the amount deducted.
4. The net amount, compared with the nisab.
5. The hawl start date and its Hijri anniversary.
6. The zakah due.

Each step links the fatwa behind it. Earned interest is shown as a separate amount to be given away, never as zakah ([en/89755](https://www.islamweb.net/en/fatwa/89755/)).
