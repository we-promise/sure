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
