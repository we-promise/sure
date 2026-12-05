# Risks and unknowns

> **Last updated:** 2026-12-05  
> **Scope:** Code-derived risks and decisions to settle before Zakat specification.  
> **Mode:** code-only  
> **Status:** Prospective policy items are [unverified] or [assumption]. See the [assumptions register](_discovery/assumptions-register.md).

## Risks grounded in existing behavior

| Risk | Existing behavior and consequence |
| --- | --- |
| High — account access and attribution | Owner and share permissions determine visibility and financial inclusion independently. A family-wide aggregate can disclose private balances, and a shared account cannot establish beneficial ownership or a percentage by itself. [Account lines 121–187](../../../app/models/account.rb#L121), [schema accounts](../../../db/schema.rb#L94) |
| High — double counting | Portfolio totals sum cash and holdings value. Summing an investment account's total alongside those same components can count value twice. Goal-linked balances and pledges also refer back to accounts, and transfer legs describe movement between accounts. [InvestmentStatement lines 40–79](../../../app/models/investment_statement.rb#L40), [Goal lines 23–30](../../../app/models/goal.rb#L23), [Transfer](../../../app/models/transfer.rb#L1) |
| High — inconsistent dates and rates | Historical balances are materialized, while the portfolio snapshot has effective holding dates and its current read path targets latest rows. FX converters have different missing-data behavior. Mixing dates or treating unavailable FX as zero can materially change the result. [Balance::Materializer lines 16–36](../../../app/models/balance/materializer.rb#L16), [Holding::PortfolioSnapshot lines 12–56](../../../app/models/holding/portfolio_snapshot.rb#L12), [Money lines 91–107](../../../lib/money.rb#L91), [Goal::CurrencyConverter](../../../app/models/goal/currency_converter.rb#L1) |
| High — debt and cash forecast semantics | Loan, credit card and recurring records represent different financial concepts. Principal, remaining statement balance, installments and anticipated bills can overlap and are not eligible deductions merely because they appear in Sure. [schema loans](../../../db/schema.rb#L1612), [CreditCard lines 115–173](../../../app/models/credit_card.rb#L115), [RecurringTransaction lines 11–22](../../../app/models/recurring_transaction.rb#L11) |
| High — historical restatement | Account sync can rebuild holdings/balances and apply provider balance overrides. A later recalculation can differ after imports, price updates, or user edits. Any need for reproducibility must be explicit. [Account::Syncer lines 8–61](../../../app/models/account/syncer.rb#L8), [Balance::Materializer lines 16–36](../../../app/models/balance/materializer.rb#L16) |
| Medium — accounting scope and signs | Report and budget scopes classify entries for their own purposes. Carrying those scopes into a wealth assessment implicitly could omit holdings or reinterpret inflows, transfers, split rows or scheduled entries. [Entry lines 149–204](../../../app/models/entry.rb#L149), [IncomeStatement lines 20–42](../../../app/models/income_statement.rb#L20), [IncomeStatement lines 217–224](../../../app/models/income_statement.rb#L217) |

## Stakeholder decisions

| ID | Question and effect |
| --- | --- |
| A-01 | [unverified] Who is assessed, and how do jointly held assets and shared accounts map to that person's beneficial ownership? Determines the data scope and access model. |
| A-02 | [unverified] Which methodology, threshold basis and benchmark source, calendar, holding period, rate and rounding rules apply? Determines the expected result and test oracle. |
| A-03 | [unverified] Which assets, securities, cash, crypto, property, business inventory, receivables and off-platform items belong in the assessment? How are purpose and other eligibility annotations supplied? |
| A-04 | [unverified] Which debts qualify, how are due dates and near-term obligations handled, and how are recurring items and statement debt deduplicated? |
| A-05 | [unverified] What is the as-of timezone, FX valuation rule, price staleness tolerance and missing-data policy? Decide when a result is partial or unavailable. |
| A-06 | [unverified] Is a saved assessment, evidence trail, manual adjustment, payment history or private export required? Decide retention and read access alongside those surfaces. |
| A-07 | [assumption] The first usable scope may need manual inputs for off-platform assets and classifications. The account/subtype, holding and recurring schemas provide financial facts, and this recon found no dedicated Zakat policy/assessment model in the searched application paths. Test the scope with the product owner. [Account associations](../../../app/models/account.rb#L17), [schema holdings](../../../db/schema.rb#L1207), [schema recurring transactions](../../../db/schema.rb#L2195) |
