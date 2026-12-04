# Zakah feature for Sure: merged findings

Sources: 3 Claude subagents (data model, integration, islamweb), 1 Grok (grok-4.7) run, final review by Codex (gpt-6.2-astra, high).
The raw per-model reports are not included here. All runs were read-only and the `sure/` repo was unchanged.

العربية: [MERGED_FINDINGS.ar.md](MERGED_FINDINGS.ar.md)

## 1. Islamweb rules (defaults confirmed by Codex)

| Topic | Default (islamweb) | Alternatives / notes |
|---|---|---|
| Rate | 2.5% of the **whole** net amount once it is ≥ nisab | Gregorian year fallback: 2.577% (en/134143), 2.575% (ar/411985). Codex: leave out of v1 |
| Cash nisab | **Lower** of 85 g pure gold and 595 g silver, priced on the due date (ar/422932, en/470932) | Gold-only allowed "without sin" (en/470932); older en/92234 and en/86321 prefer gold. Show both values |
| Combining wealth | Cash, gold, silver and trade goods are combined (en/81848, en/401332) | Physical metal alone uses its own nisab. Don't apply the cash nisab to a lone gold holding |
| Hawl | Hijri year. A dip below nisab resets it (ar/364963, en/151353) | Recommended: pay on everything at the first nisab's anniversary (en/49483); strictly, new money has its own hawl (en/16627) |
| Debts you owe | **Maliki:** outstanding debt (due and deferred) minus surplus non-zakatable assets; deduct only the uncovered part (en/298531, en/350707, en/116828, en/426541) | Never offset against your home or needed car (en/87557). Precaution: deduct nothing. Article 185563 says this year's installments. Leave interest out of the debt (ar/137557) |
| Debts owed to you | Able, willing debtor: include yearly (en/82524, ar/860). Insolvent or delaying debtor: one year on receipt (ar/2861) | Deferral allowed for good debts too (en/424828) |
| Interest earned | Not zakatable. Give all of it away; it does not count as zakah (en/89755) | Shown as a separate "purification" amount |
| Shares | Trading: market value (en/20049, en/84386) | Long-term in a fixed-asset company: dividends only (en/142781). Trading company: market value. Mixed company: market value minus fixed assets |
| Funds/ETFs | Market value (en/101614) | Riba funds: capital and lawful profit only (en/101882) |
| Pensions/401k | Depends on the contract (en/381421, en/83679, en/338818, en/88934) | The subtype alone can't decide this. Codex: mark as "needs review" |
| Crypto | **No ruling.** islamweb advises not dealing in it (en/525448, Jan 2026; ar/441481) | "Needs review". Any market-value option must say it is not from islamweb |
| Home, rental property, cars | Own home and personal cars: none. Rental property: only the rent (once saved as cash) | Property for resale: market value, only with firm intent at purchase (en/344731) |
| Women's worn jewelry | No zakah (majority view, en/516292) | Paying as a precaution is recommended. en/89106 conflicts for occasion-only jewelry |

## 2. Where the code goes (Sure repo)

- **Calculator:** a PORO in `app/models/` (e.g. `zakah_statement.rb`), shaped like `InvestmentStatement` (`app/models/investment_statement.rb`), with a factory on `Family` near `family.rb:627`. No service objects (repo rule).
  - Don't reuse the `BalanceSheet` or `InvestmentStatement` totals as-is: a missing FX rate counts as 0 and they include excluded or shared accounts. Zakah needs an explicit "incomplete" state.
- **Data inputs:**
  - `accounts.balance` / `cash_balance`, the accountable types and subtypes (`depository.rb`, `investment.rb`, …), `holdings`, `exchange_rates`, `families.currency`.
  - Liabilities come from `Loan`, `CreditCard` and `OtherLiability`.
- **Metal prices:**
  - XAU and XAG are already currencies (`config/currencies.yml:1275`, troy ounces; divide by 31.1034768 for grams).
  - Codex checked that the Frankfurter v2 API (`app/models/provider/frankfurter.rb`) returns XAU/USD and XAG/USD. This **corrects Grok**, which said Frankfurter couldn't price metals.
  - Keep a manual price fallback.
- **Settings:**
  - Zakah is **per person**. Use `users.preferences` jsonb (`User#with_locked_preferences`, `user.rb:801`) or a `Family::BayesSettings`-style value object.
  - The family is only the access boundary (`Current.user.accessible_accounts`).
- **Ownership pitfall (missed by both teams, found by Codex):**
  - Migration `db/migrate/20260324100001_backfill_account_owners_and_shares.rb` set the admin as owner of every old account.
  - So `owner_id` can name the wrong payer. Ask the user for their share of each account.
- **Hawl:**
  - `Balance::ChartSeriesBuilder` (carries the last balance forward) is **not reliable enough** to prove the hawl automatically. Reasons: accounts count as 0 before their first row, it can use a future FX rate, and opening balances default to two years back.
  - Have the user confirm their Hijri anniversary and that they stayed above nisab. The chart can be a hint only.
- **UI:**
  - Preview-gated page like `PortfoliosController` (`require_preview_features!`), view style like `app/views/plans/*`.
  - Build it from `DS::Card` / `DetailRow` / `Alert` / `ProgressRing`.
  - Add a nav helper like `portfolio_nav_item` (`application_helper.rb:166`).
  - Add locales `config/locales/views/zakah/en.yml`, plus the nav and breadcrumb keys.
- **Settings page (optional):** model it on `Settings::AiPromptsController`. Page keys go in their own locale folder (`test/i18n_test.rb` enforces this).
- **Optional extras:** an AI/MCP tool `Assistant::Function::GetZakah` (one registry entry in `assistant.rb` covers both chat and MCP), an API endpoint modeled on `api/v1/balance_sheet`, and a dashboard card (`pages_controller.rb` section builders).
- **Tests:** Minitest and fixtures (`dylan_family` has one account of each type). Run `bin/rails test`, rubocop, erb_lint, `npm run lint` and brakeman.
- **Out of scope:** mobile (Flutter) and desktop (Tauri). Arabic/RTL is not supported yet (`ar` isn't in `SUPPORTED_LOCALES` and there is no `dir`), so treat it as a stretch goal.

## 3. Data Sure doesn't have (the user must enter it)

Hijri anniversary and confirmation that the hawl is complete; the user's share of each account; interest included in balances; surplus non-zakatable assets (for the debt offset); intent for property, shares and other assets; gold grams, karat and purpose; receivables and the debtor's quality; pension access; zakah already paid. `securities.asset_sub_class` exists but is never filled.

## 4. Codex verdicts on disagreements

| Topic | Verdict |
|---|---|
| Cash nisab | Both teams agree: use the lower one and show both |
| Debt deduction | Claude's islamweb agent and Grok are right (Maliki, due and deferred debts). Claude's data agent's "next 12 months" default is wrong |
| Crypto | Claude's citations hold up. Grok's "cash analogy" is not islamweb's position |
| Retirement | All four fatwas matter. Grok's "can the employee withdraw?" test is too narrow |
| Long-term shares | Both teams are correct within the conditions stated |
| Hawl | Hijri anniversary at 2.5%. Don't use a fixed 354-day timer, which can say the year is complete too early |
| ForwardCalculator rows | Grok is right: rows stop at the last entry or holding date, then carry forward |
| Frankfurter metals | Grok is wrong: the provider does return XAU and XAG |

## 5. Recommended MVP (about 20 hours, from Codex)

One preview-gated **"Cash Zakah estimate"** page:
- 0–5h: calculator PORO plus tests (exactly at nisab, just below, partial debt coverage).
- 5–10h: inputs. Suggest balances from accessible depository and brokerage-cash accounts; let the user adjust their share; dated metal quotes with a manual fallback.
- 10–15h: the page with DS components and i18n; hawl confirmation; flags for retirement, crypto, securities, bullion and receivables that haven't been reviewed.
- 15–20h: edge-case tests (shared accounts, preview off, missing FX, incomplete hawl), lint, and a demo rehearsal.

Formula: `deductible = max(eligible_debt − surplus_assets, 0)`; `net = max(lawful_cash − deductible, 0)`; if the hawl is confirmed and `net ≥ min(gold_nisab, silver_nisab)`, then `zakah = net × 2.5%`. Otherwise show "below nisab" or "estimate incomplete". Show interest to give away as a separate amount, not as zakah.
