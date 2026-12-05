# Assumptions register

> **Last updated:** 2026-12-05  
> **Purpose:** Decisions and documentation discrepancies to carry into validation.

| ID | Item | Flag | Confidence | Impact if unresolved | Source | Who can confirm | Why parked | Next step |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| A-01 | Assessment subject and beneficial ownership | [unverified] | L | Private balances may be exposed or attributed incorrectly | [Account access](../../../../app/models/account.rb#L121) | FTS product owner and privacy owner | needs SME | Validate individual, household and jointly held examples |
| A-02 | Methodology, nisab source, calendar, hawl, rates and rounding | [unverified] | L | No accepted expected calculation | [Risks](../RISKS_AND_UNKNOWNS.md) | Zakat domain specialist | needs SME | Approve methodology and worked examples |
| A-03 | Asset eligibility and classification | [unverified] | L | Portfolio or personal assets may be counted at the wrong value | [Accountable](../../../../app/models/concerns/accountable.rb#L1), [Holding](../../../../app/models/holding.rb#L16) | Zakat domain specialist and FTS product owner | needs SME | Define rule inputs and edge cases |
| A-04 | Debt and recurring obligation deductions | [unverified] | L | Principal, due amounts and forecast bills could be deducted twice | [CreditCard](../../../../app/models/credit_card.rb#L115), [RecurringTransaction](../../../../app/models/recurring_transaction.rb#L11) | Zakat domain specialist | needs SME | Approve debt categories and deduction timing |
| A-05 | Assessment date, pricing and missing FX | [unverified] | L | Stale or incomplete snapshot could look authoritative | [Money](../../../../lib/money.rb#L91), [Portfolio snapshot](../../../../app/models/holding/portfolio_snapshot.rb#L25) | Finance/data owner and FTS product owner | needs SME | Define date, source, fallbacks and completeness |
| A-06 | Saved assessments, adjustments, payments and exports | [unverified] | L | Reproducibility, retention and disclosure boundaries undefined | [Account sync](../../../../app/models/account/syncer.rb#L8) | FTS product owner and privacy owner | needs SME | Decide what must be retained and who can read it |
| A-07 | Manual data for off-platform assets or classification | [assumption] | M | Scope may assume inputs users cannot supply or validate | [Account](../../../../app/models/account.rb#L17), [holdings schema](../../../../db/schema.rb#L1207) | FTS product owner | needs SME | Validate representative households and decide first-release scope |
| A-08 | Use of existing UI primitives, preview access and navigation placement | [assumption] | M | Unvalidated workflow or access expectations could shape the screen prematurely | [UI components](../UI_COMPONENTS.md) | FTS product owner and design lead | needs SME | Validate intended users and entry point |
| A-09 | Suite health and runtime configuration | [unverified] | L | Source-declared coverage and availability do not establish a passing or configured environment | [Testing baseline](../TESTING_BASELINE.md) | Sure maintainer | not reached | Verify in an authorized test environment during implementation preparation |
| A-10 | Optional assistant, MCP or outbound AI exposure | [unverified] | L | Users could share assessment data without a defined consent boundary | [AI baseline](../EXISTING_AI.md), [Integration points](../INTEGRATION_POINTS.md) | FTS product owner and privacy owner | needs SME | Decide the scope and consent before exposing assessment data |

## Documentation reconciliation

| ID | Existing statement | Flag | Code-derived correction | Reconciliation |
| --- | --- | --- | --- | --- |
| D-01 | Investment contributions count as expenses. [Architecture guide](../../../../docs/llm-guides/architecture.md#L91) | [outdated] | The income statement classifies contributions as expense or investment based on the family setting. Its SQL continues to classify loan payments as expense. [ScopedTransactionsQuery](../../../../app/models/income_statement/scoped_transactions_query.rb#L13) | Correction recorded here and in the baseline. Existing guide awaits maintainer review. |
| D-02 | The budget exclusion examples name funds movement and credit-card payments. [Architecture guide](../../../../docs/llm-guides/architecture.md#L91) | [outdated] | The analytics exclusion list also includes `one_time`. The uncategorized filter and transfer-kind lists serve different purposes. [Transaction](../../../../app/models/transaction.rb#L189) | Correction recorded here and in the baseline. Existing guide awaits maintainer review. |
| D-03 | The AI guide introduces RubyLLM transports as the route for Sure AI calls. [AI guide](../../../../docs/llm-guides/ai-pipeline.md#L3) | [outdated] | Routed AI workloads use those transports. The chat model provider lookup still uses the registry, consistent with the chat exception later in the guide. [Assistant::Provided](../../../../app/models/assistant/provided.rb#L4), [AI guide](../../../../docs/llm-guides/ai-pipeline.md#L131) | Scope correction recorded here and in the baseline. Existing guide awaits maintainer review. |

Reconciliation counts for this code-only pass are three documentation items flagged and corrected in the discovery baseline, zero asked or stakeholder-confirmed, and three parked for a Sure maintainer to review the original wording.
