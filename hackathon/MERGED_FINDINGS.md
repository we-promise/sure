# Zakah feature for Sure: merged findings

**Who produced this:** three Claude subagents (data model, integration, Islamweb rules), one Grok run (grok-4.7), and a final review by Codex (gpt-6.2-astra, high reasoning). The raw per-model reports are not included here.

العربية: [MERGED_FINDINGS.ar.md](MERGED_FINDINGS.ar.md)

**How the sources were checked (2026-12-04):**
- Every Islamweb link below was fetched and returned HTTP 200 with a matching page title.
- The passages behind the main debt and nisab claims were read in the original text.
- Every code path exists at the commit checked (`fc0565524`), and the cited line matches the claim.
- The `sure/` repo was not modified.

Code links are relative to this file (`../app/...`). Arabic fatwas are marked **[AR]**.

---

## 1. Islamweb rules (defaults confirmed by Codex)

### Rate and hawl
- **Rate.** 2.5% of the **whole** net amount, not just the part above nisab. Source: [en/470932 – Nisab of Gold and Silver Differ in Value: Which One to Opt For](https://www.islamweb.net/en/fatwa/470932/).
- **The year must be lunar (Hijri).** A solar year shortchanges the poor. Source: [en/49483 – How to give Zakah on one's salary](https://www.islamweb.net/en/fatwa/49483/).
- **If wealth drops below nisab during the year, the hawl breaks** and restarts when nisab is reached again. Sources: [en/151353 – Money falling below the Nisaab during the year, then exceeding it afterwards](https://www.islamweb.net/en/fatwa/151353/), [[AR] 364963 – إذا نقص المال عن النصاب قبل انتهاء الحول](https://www.islamweb.net/ar/fatwa/364963/).
- **New money:**
  - Strictly, each new amount has its own hawl. Source: [en/16627 – Property gained during the year should have its Zakah paid at the end of the lunar year](https://www.islamweb.net/en/fatwa/16627/).
  - The recommended practical method is to pay on everything held on the anniversary of first reaching nisab. Source: [en/49483](https://www.islamweb.net/en/fatwa/49483/).
  - Profit on your wealth follows that wealth's hawl; new income such as salary or rent starts its own, or may be paid with the rest on the first anniversary as early payment, which the majority allow. Source: [[AR] 140040 – كيف يزكي من له مال وأسهم وعروض تجارية](https://www.islamweb.net/ar/fatwa/140040/).
- **Gregorian-year fallback (not used in v1).**
  - 2.577%: [en/134143 – Zakah on a restricted investment deposit in an Islamic bank](https://www.islamweb.net/en/fatwa/134143/).
  - 2.575%: [[AR] 411985 – أحكام من يدفع زكاته قبل الحول](https://www.islamweb.net/ar/fatwa/411985/).

### Nisab
- **Default for cash: the lower of 85 g pure gold and 595 g silver** (usually silver), priced on the due date.
  - Islamweb's adopted fatwa: [[AR] 422932 – هل يُقدّر نصاب العملات الورقية بالذهب أم بالفضة](https://www.islamweb.net/ar/fatwa/422932/).
  - Confirmed in English, which also says following the gold-only view is no sin: [en/470932](https://www.islamweb.net/en/fatwa/470932/).
- **Older English fatwas prefer gold:** [en/92234 – Assessing the Nisaab of Bank Notes](https://www.islamweb.net/en/fatwa/92234/) and [en/86321 – Gold is the basis for the Zakah of cash](https://www.islamweb.net/en/fatwa/86321/). The app should show both values.
- **Cash, gold, silver and trade goods are combined to reach one nisab**, even when none reaches it alone. Zakah is 2.5% of the total.
  - Cash, gold and silver: [en/401332 – Zakah Due on Cash, Gold and Silver](https://www.islamweb.net/en/fatwa/401332/) (*"they should all be added to the cash, and then 2.5 percent of the total amount must be paid"*, the majority view). Gold with silver: [en/81848 – Adding gold and silver together for Zakah](https://www.islamweb.net/en/fatwa/81848/), which notes that al-Shafi'i did not combine them. Neither fatwa covers trade goods.
  - Trade goods, including shares held for trading, with cash: [[AR] 331138 – عروض التجارة تضم إلى النقود في الزكاة](https://www.islamweb.net/ar/fatwa/331138/): *"عروض التجارة، تضم إلى النقود في الزكاة، ويكمل كل منهما نصاب الآخر"* ("trade goods are added to cash, and each completes the other's nisab"); it quotes al-Mughni that there is no disagreement on this. Also [[AR] 484021 – ضم الأموال الزكوية بعضها إلى بعض وإخراج الزكاة منها إذا بلغت نصابا](https://www.islamweb.net/ar/fatwa/484021/) and [[AR] 140040 – كيف يزكي من له مال وأسهم وعروض تجارية](https://www.islamweb.net/ar/fatwa/140040/).
- **The two fatwas differ on the gold nisab:** [en/81848](https://www.islamweb.net/en/fatwa/81848/) gives 85 g, [en/401332](https://www.islamweb.net/en/fatwa/401332/) gives 84 g. This report uses 85 g.
- **Gold below 24k:** pure grams = grams × karat ÷ 24. Source: [en/401332](https://www.islamweb.net/en/fatwa/401332/).

### Debts you owe
- **Islamweb follows the Maliki view.** Debt is deducted, but first set it against surplus assets that are not zakatable. Only the uncovered part reduces your wealth.
  - [en/298531 – Zakah on a debt that has to be returned over nine years](https://www.islamweb.net/en/fatwa/298531/): *"The view that we adopt here in Islamweb … is the view of Imaam Maalik."*
  - [en/116828 – Debt may not prevent one from paying Zakah](https://www.islamweb.net/en/fatwa/116828/)
  - [en/426541 – Deducting the Value of Debt from the Nisaab When Paying Zakaah](https://www.islamweb.net/en/fatwa/426541/)
- **Due and deferred debts are deducted alike.** Source: [en/350707 – Zakaah on loan kept in bank account](https://www.islamweb.net/en/fatwa/350707/): *"Deferred installments are deducted from the debt just like the due debts."*
- **Never offset debt against your home or the car you need.** Source: [en/87557 – Paying Zakah for business which has credit transactions](https://www.islamweb.net/en/fatwa/87557/).
- **Alternative view.** An Islamweb article (not a fatwa) says to deduct only this year's installments (installment × 12). Source: [Summary of Zakah rulings (article 185563)](https://www.islamweb.net/en/article/185563/).
- **Interest owed.** The safer course is not to deduct interest (riba) owed. Source: [[AR] 137557 – الأرباح تزكى بزكاة أصل المال](https://www.islamweb.net/ar/fatwa/137557/): *"والذي نراه أن الأحوط هو ألا يخصم هذه الفوائد"* ("our view is that the safer course is not to deduct this interest").

### Money owed to you
- **Debtor who is able and willing to pay:** include the debt every year. Sources: [en/82524 – Zakaah on loans](https://www.islamweb.net/en/fatwa/82524/), [[AR] 860 – ادفع الزكاة إذا كان المدين غير معسر ولا مماطل](https://www.islamweb.net/ar/fatwa/860/).
- **Debtor who is insolvent or delaying:** pay one year once the money comes back. Source: [[AR] 2861 – إذا كان للدائن مال عند المدين المعسر أو المماطل…](https://www.islamweb.net/ar/fatwa/2861/).
- **Deferring until receipt is also allowed.** Source: [en/424828 – Not Obliged to Pay Zakaah on Loan until You Receive It](https://www.islamweb.net/en/fatwa/424828/).

### Interest you earned
- Interest is not zakatable. All of it must be given away, and it does not count as zakah. Source: [en/89755 – Zakat on money in banks](https://www.islamweb.net/en/fatwa/89755/).

### Shares and funds
- **Shares held for trading:** zakah on market value. Sources: [en/20049 – The Zakah of shares depends upon your intention in sharing](https://www.islamweb.net/en/fatwa/20049/), [en/84386 – Calculating Zakah on stocks](https://www.islamweb.net/en/fatwa/84386/).
- **Shares held long-term in a fixed-asset company:** zakah on dividends only. Source: [en/142781 – Zakah on shares bought for the purpose of benefitting from their revenue](https://www.islamweb.net/en/fatwa/142781/).
- **Mutual funds:** zakah on market value. Source: [en/101614 – Zakat on money invested in Mutual Funds](https://www.islamweb.net/en/fatwa/101614/).
- **Funds involved in riba:** zakah on capital and lawful profit only. Source: [en/101882 – Zakat on money invested in a mutual fund for 10 years](https://www.islamweb.net/en/fatwa/101882/).

### Pensions and 401(k): depends on the contract, so mark "needs review"
- [en/381421 – No Zakaat on Retirement Money](https://www.islamweb.net/en/fatwa/381421/)
- [en/83679 – Zakaah on Retirement Fund](https://www.islamweb.net/en/fatwa/83679/)
- [en/338818 – Paying zakah on funds contributed to retirement pension plan](https://www.islamweb.net/en/fatwa/338818/)
- [en/88934 – Zakat on pension plans](https://www.islamweb.net/en/fatwa/88934/)

### Crypto: no ruling, so mark "needs review"
- Islamweb advises against dealing in digital currencies. Source: [en/525448 – Dealing in Digital Currencies](https://www.islamweb.net/en/fatwa/525448/).
- It also cites a fiqh council calling for further study. Source: [[AR] 441481 – حكم التعامل بالعملات الألكترونية](https://www.islamweb.net/ar/fatwa/441481/).
- Treating crypto like cash (Grok's suggestion) is **not** from Islamweb.

### Property and jewelry
- **Own home:** no zakah. **Land held for resale:** zakah on market value, but only with a firm intention to sell at the time of purchase. Source: [en/344731 – Zakaah on land kept for future sale](https://www.islamweb.net/en/fatwa/344731/).
- **Women's jewelry that is worn:** no zakah (majority view); paying anyway as a precaution is recommended. Source: [en/516292 – Paying Zakah on Jewellery](https://www.islamweb.net/en/fatwa/516292/).
- **Conflict:** this fatwa says zakah is due on jewelry worn only on special occasions: [en/89106 – Zakat on gold jewelry](https://www.islamweb.net/en/fatwa/89106/).
- **Zakah is individual.** A husband's and a wife's wealth are assessed separately. Source: [en/516292](https://www.islamweb.net/en/fatwa/516292/).

---

## 2. Where the code goes in Sure

| Concern | What to do | Evidence |
|---|---|---|
| Calculator | A PORO in `app/models/`, shaped like `InvestmentStatement`, with a factory method on Family | [investment_statement.rb:39](../app/models/investment_statement.rb) (cash/holdings split), [family.rb:627](../app/models/family.rb) (`investment_statement(user:)`) |
| Don't reuse existing totals | A missing FX rate counts as 0, and the report scope includes shared and excluded accounts | [investment_statement.rb:483](../app/models/investment_statement.rb), [investment_statement.rb:944](../app/models/investment_statement.rb) (`report_accounts`), [balance_sheet/account_totals.rb:101](../app/models/balance_sheet/account_totals.rb) |
| Gold and silver prices | XAU and XAG are already currencies, in troy ounces (÷ 31.1034768 for grams). The Frankfurter provider returns both | [config/currencies.yml:1275](../config/currencies.yml) (xag), [:1289](../config/currencies.yml) (xau), [provider/frankfurter.rb:48](../app/models/provider/frankfurter.rb), [exchange_rate/provided.rb:18](../app/models/exchange_rate/provided.rb). Live check: [XAU/USD](https://api.frankfurter.dev/v2/rate/XAU/USD?date=2026-06-03) = 4479.67, [XAG/USD](https://api.frankfurter.dev/v2/rate/XAG/USD?date=2026-06-03) = 75.337 |
| Settings, per person | `users.preferences` JSONB with locked updates, or a value object in the style of `BayesSettings` | [user.rb:801](../app/models/user.rb), [family.rb:418](../app/models/family.rb), [family/bayes_settings.rb](../app/models/family/bayes_settings.rb) |
| Access boundary | Use `Current.user.accessible_accounts`. `include_in_finances` only controls reporting | [user.rb:231](../app/models/user.rb), [account.rb:179](../app/models/account.rb) |
| **Ownership pitfall** (missed by both teams) | A migration made the admin (or first user) the owner of every older account, so `owner_id` can name the wrong person. Ask the user for their share | [20260324100001_backfill_account_owners_and_shares.rb:6](../db/migrate/20260324100001_backfill_account_owners_and_shares.rb) |
| Hawl from balance history is unreliable | Accounts count as 0 before their first row, it can use a future FX rate, and opening balances default to two years back. Have the user confirm the anniversary instead | [balance/chart_series_builder.rb:180](../app/models/balance/chart_series_builder.rb), [:216](../app/models/balance/chart_series_builder.rb), [account/opening_balance_manager.rb:68](../app/models/account/opening_balance_manager.rb), [balance/forward_calculator.rb:141](../app/models/balance/forward_calculator.rb) |
| Classifying securities | `asset_sub_class` (precious_metal, crypto) exists but nothing fills it | [security.rb:50](../app/models/security.rb) |
| Imported bullion | IBKR already imports spot metals, so a manual gold entry could double-count | [ibkr_account/holdings_processor.rb:4](../app/models/ibkr_account/holdings_processor.rb) |
| Preview gate | A per-user flag, a controller guard and a nav helper | [user.rb:1042](../app/models/user.rb), [portfolios_controller.rb:4](../app/controllers/portfolios_controller.rb), [concerns/preview_gateable.rb:12](../app/controllers/concerns/preview_gateable.rb), [application_helper.rb:110](../app/helpers/application_helper.rb), [:166](../app/helpers/application_helper.rb) (`portfolio_nav_item`) |
| Settings page (optional) | Model it on the AI prompts settings page. Page-specific text keys go in their own locale folder | [settings/ai_prompts_controller.rb](../app/controllers/settings/ai_prompts_controller.rb), [test/i18n_test.rb](../test/i18n_test.rb) |
| AI and MCP tool (optional) | One registry entry exposes the tool in both chat and MCP | [assistant.rb:17](../app/models/assistant.rb) (`PREVIEW_FUNCTION_CLASSES`) |
| Dashboard card (optional) | Add a section layout and a builder | [pages_controller.rb:10](../app/controllers/pages_controller.rb) |
| Arabic / right-to-left (stretch goal) | `ar` is not a supported locale, and the page language is hard-coded to `lang="en"` | [languages_helper.rb:158](../app/helpers/languages_helper.rb), [layouts/shared/_htmldoc.html.erb:7](../app/views/layouts/shared/_htmldoc.html.erb) |
| Tests and checks | Minitest with fixtures (one account of each type); the repo's pre-PR checklist | [test/fixtures/accounts.yml](../test/fixtures/accounts.yml), [docs/llm-guides/development.md:38](../docs/llm-guides/development.md) |

---

## 3. Data Sure doesn't have (the user must enter it)

| Missing input | Why it's needed (source) |
|---|---|
| Hijri anniversary, and confirmation the hawl is complete | [en/49483](https://www.islamweb.net/en/fatwa/49483/), [en/151353](https://www.islamweb.net/en/fatwa/151353/) |
| The user's share of each account | [en/516292](https://www.islamweb.net/en/fatwa/516292/); ownership pitfall above |
| Interest included in balances | [en/89755](https://www.islamweb.net/en/fatwa/89755/) |
| Surplus non-zakatable assets, for the debt offset | [en/298531](https://www.islamweb.net/en/fatwa/298531/), [en/116828](https://www.islamweb.net/en/fatwa/116828/) |
| Intention for property and shares | [en/344731](https://www.islamweb.net/en/fatwa/344731/), [en/20049](https://www.islamweb.net/en/fatwa/20049/) |
| Gold grams, karat and purpose | [en/401332](https://www.islamweb.net/en/fatwa/401332/), [en/516292](https://www.islamweb.net/en/fatwa/516292/) |
| Receivables, and how reliable each debtor is | [en/82524](https://www.islamweb.net/en/fatwa/82524/), [[AR] 2861](https://www.islamweb.net/ar/fatwa/2861/) |
| Pension contract and access | [en/83679](https://www.islamweb.net/en/fatwa/83679/), [en/338818](https://www.islamweb.net/en/fatwa/338818/) |

---

## 4. Codex verdicts on disagreements

| Topic | Verdict | Source |
|---|---|---|
| Cash nisab | Both teams agree: use the lower nisab and show both values | [[AR] 422932](https://www.islamweb.net/ar/fatwa/422932/), [en/470932](https://www.islamweb.net/en/fatwa/470932/) |
| Debt deduction | Maliki rule, with due and deferred debts deducted alike. The Claude data agent's "next 12 months" default was wrong | [en/298531](https://www.islamweb.net/en/fatwa/298531/), [en/350707](https://www.islamweb.net/en/fatwa/350707/) |
| Crypto | Claude's citations hold. Grok's cash analogy is not Islamweb's position | [en/525448](https://www.islamweb.net/en/fatwa/525448/), [[AR] 441481](https://www.islamweb.net/ar/fatwa/441481/) |
| Retirement | All four fatwas matter. Grok's "can the employee withdraw it?" test is too narrow | [381421](https://www.islamweb.net/en/fatwa/381421/), [83679](https://www.islamweb.net/en/fatwa/83679/), [338818](https://www.islamweb.net/en/fatwa/338818/), [88934](https://www.islamweb.net/en/fatwa/88934/) |
| Long-term shares | Both teams are correct within the stated conditions | [en/142781](https://www.islamweb.net/en/fatwa/142781/), [en/84386](https://www.islamweb.net/en/fatwa/84386/) |
| Hawl | Use the Hijri anniversary with 2.5%. Don't use a fixed 354-day timer | [en/49483](https://www.islamweb.net/en/fatwa/49483/), [en/134143](https://www.islamweb.net/en/fatwa/134143/) |
| Balance rows | Grok was right: rows stop at the last entry or holding | [forward_calculator.rb:141](../app/models/balance/forward_calculator.rb) |
| Frankfurter metal prices | Grok was wrong: the provider returns XAU and XAG | [XAU/USD](https://api.frankfurter.dev/v2/rate/XAU/USD?date=2026-06-03), [XAG/USD](https://api.frankfurter.dev/v2/rate/XAG/USD?date=2026-06-03) |

---

## 5. Recommended MVP (about 20 hours, from Codex)

Build one preview-gated **"Cash Zakah estimate"** page:
- **Hours 0–5:** the calculator PORO, with tests for exactly at nisab, just below nisab, and partial debt coverage.
- **Hours 5–10:** the inputs. Pre-fill accessible bank accounts and brokerage cash. Let the user adjust their share. Use dated metal quotes, with a manual fallback.
- **Hours 10–15:** the page, built from DS components with translated text. Add hawl confirmation. Flag retirement, crypto, securities, bullion and receivables that haven't been reviewed.
- **Hours 15–20:** edge-case tests (shared accounts, preview off, missing FX, incomplete hawl), lint, and a demo rehearsal.

**Formula:**
```
deductible = max(eligible_debt - surplus_assets, 0)
net        = max(lawful_cash - deductible, 0)
zakah      = net × 2.5%   if the hawl is confirmed and net >= min(gold_nisab, silver_nisab)
```
Otherwise show "below nisab" or "estimate incomplete". Show interest to be given away as a separate amount, never as zakah.

---

## 6. Sources

### Islamweb fatwas (English)
| ID | Title | URL |
|---|---|---|
| 16627 | Property gained during the year should have its Zakah paid at the end of the lunar year | https://www.islamweb.net/en/fatwa/16627/ |
| 20049 | The Zakah of shares depends upon your intention in sharing | https://www.islamweb.net/en/fatwa/20049/ |
| 49483 | How to give Zakah on one's salary | https://www.islamweb.net/en/fatwa/49483/ |
| 81848 | Adding gold and silver together for Zakah | https://www.islamweb.net/en/fatwa/81848/ |
| 82524 | Zakaah on loans | https://www.islamweb.net/en/fatwa/82524/ |
| 83679 | Zakaah on Retirement Fund | https://www.islamweb.net/en/fatwa/83679/ |
| 84386 | Calculating Zakah on stocks | https://www.islamweb.net/en/fatwa/84386/ |
| 86321 | Gold is the basis for the Zakah of cash | https://www.islamweb.net/en/fatwa/86321/ |
| 87557 | Paying Zakah for business which has credit transactions | https://www.islamweb.net/en/fatwa/87557/ |
| 88934 | Zakat on pension plans | https://www.islamweb.net/en/fatwa/88934/ |
| 89106 | Zakat on gold jewelry | https://www.islamweb.net/en/fatwa/89106/ |
| 89755 | Zakat on money in banks | https://www.islamweb.net/en/fatwa/89755/ |
| 92234 | Assessing the Nisaab of Bank Notes | https://www.islamweb.net/en/fatwa/92234/ |
| 101614 | Zakat on money invested in Mutual Funds | https://www.islamweb.net/en/fatwa/101614/ |
| 101882 | Zakat on money invested in a mutual fund for 10 years | https://www.islamweb.net/en/fatwa/101882/ |
| 116828 | Debt may not prevent one from paying Zakah | https://www.islamweb.net/en/fatwa/116828/ |
| 134143 | Zakah on a restricted investment deposit in an Islamic bank | https://www.islamweb.net/en/fatwa/134143/ |
| 142781 | Zakah on shares bought for the purpose of benefitting from their revenue | https://www.islamweb.net/en/fatwa/142781/ |
| 151353 | Money falling below the Nisaab during the year, then exceeding it afterwards | https://www.islamweb.net/en/fatwa/151353/ |
| 298531 | Zakah on a debt that has to be returned over nine years | https://www.islamweb.net/en/fatwa/298531/ |
| 338818 | Paying zakah on funds contributed to retirement pension plan | https://www.islamweb.net/en/fatwa/338818/ |
| 344731 | Zakaah on land kept for future sale | https://www.islamweb.net/en/fatwa/344731/ |
| 350707 | Zakaah on loan kept in bank account | https://www.islamweb.net/en/fatwa/350707/ |
| 381421 | No Zakaat on Retirement Money | https://www.islamweb.net/en/fatwa/381421/ |
| 401332 | Zakah Due on Cash, Gold and Silver | https://www.islamweb.net/en/fatwa/401332/ |
| 424828 | Not Obliged to Pay Zakaah on Loan until You Receive It | https://www.islamweb.net/en/fatwa/424828/ |
| 426541 | Deducting the Value of Debt from the Nisaab When Paying Zakaah | https://www.islamweb.net/en/fatwa/426541/ |
| 470932 | Nisab of Gold and Silver Differ in Value: Which One to Opt For | https://www.islamweb.net/en/fatwa/470932/ |
| 516292 | Paying Zakah on Jewellery | https://www.islamweb.net/en/fatwa/516292/ |
| 525448 | Dealing in Digital Currencies | https://www.islamweb.net/en/fatwa/525448/ |

### Islamweb fatwas (Arabic)
| ID | Title | URL |
|---|---|---|
| 860 | ادفع الزكاة إذا كان المدين غير معسر ولا مماطل | https://www.islamweb.net/ar/fatwa/860/ |
| 2861 | إذا كان للدائن مال عند المدين المعسر أو المماطل فعليه زكاة ماله عند قبضه لسنة واحدة | https://www.islamweb.net/ar/fatwa/2861/ |
| 137557 | الأرباح تزكى بزكاة أصل المال (also covers not deducting interest owed) | https://www.islamweb.net/ar/fatwa/137557/ |
| 140040 | كيف يزكي من له مال وأسهم وعروض تجارية | https://www.islamweb.net/ar/fatwa/140040/ |
| 331138 | عروض التجارة تضم إلى النقود في الزكاة | https://www.islamweb.net/ar/fatwa/331138/ |
| 364963 | إذا نقص المال عن النصاب قبل انتهاء الحول | https://www.islamweb.net/ar/fatwa/364963/ |
| 411985 | أحكام من يدفع زكاته قبل الحول | https://www.islamweb.net/ar/fatwa/411985/ |
| 422932 | هل يُقدّر نصاب العملات الورقية بالذهب أم بالفضة | https://www.islamweb.net/ar/fatwa/422932/ |
| 441481 | حكم التعامل بالعملات الألكترونية | https://www.islamweb.net/ar/fatwa/441481/ |
| 484021 | ضم الأموال الزكوية بعضها إلى بعض وإخراج الزكاة منها إذا بلغت نصابا | https://www.islamweb.net/ar/fatwa/484021/ |

### Islamweb article
| ID | Title | URL |
|---|---|---|
| 185563 | Summary of Zakah rulings | https://www.islamweb.net/en/article/185563/ |

### Other sources
- Frankfurter v2 metal quotes, checked live: https://api.frankfurter.dev/v2/rate/XAU/USD?date=2026-06-03 and https://api.frankfurter.dev/v2/rate/XAG/USD?date=2026-06-03
- The per-team reports (Claude, Grok, Codex) carry further citations; they are kept outside the repo.
