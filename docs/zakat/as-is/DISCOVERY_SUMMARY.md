# Discovery summary

> **Last updated:** 2026-12-05  
> **Scope:** FTS Hackathon discovery outcome, reusable functionality and next decisions.  
> **Mode:** code-only  
> **Status:** Source baseline ready for stakeholder validation. See the [assumptions register](_discovery/assumptions-register.md).

Sure combines a family-scoped ledger with historical account balances, investment holdings, FX rates, recurring bills, budgets and goals. Its ownership, sharing, report scopes and valuation paths provide a starting point for a Zakat assessment. [Overview and snapshot](BASELINE.md), [architecture](ARCHITECTURE.md), [business logic](BUSINESS_LOGIC.md).

## Findings to carry forward

- Account types, posted entries, dated balances, security positions and dated FX can supply values. Account visibility, financial inclusion and beneficial ownership are distinct questions. [Schema](DATABASE_SCHEMA.md), [reusable services](REUSABLE_SERVICES.md).
- Existing net worth, investment returns, budget calculations and credit-card statements embody finance-specific rules. Preserve those behaviors and evaluate the inputs against an independently approved assessment policy. [Business logic](BUSINESS_LOGIC.md), [integration points](INTEGRATION_POINTS.md).
- Historical valuation requires tracking data date, currency, source and completeness. Account sync and import paths can alter the values available for a past date. [Data flow](DATA_FLOW.md), [risks](RISKS_AND_UNKNOWNS.md).
- Existing UI conventions and server-side access controls provide precedents. Sure also has assistant infrastructure with provider routing and tool invocation. Its presence creates no requirement for AI in the calculation. [UI components](UI_COMPONENTS.md), [AI](EXISTING_AI.md).

## Recommended next steps

1. Have the product owner and a Zakat domain specialist settle the assessment subject, methodology, thresholds, eligible assets, debt deductions and exceptions using synthetic examples.
2. Have the finance/data owner and product owner agree the assessment date, FX and price provenance, ways to handle gaps and stale data, and reproducibility expectations. Agree privacy boundaries for shared holdings and any saved assessments or exports.
3. Turn those decisions into acceptance criteria and synthetic scenarios, including mixed currencies, shared versus private accounts, missing prices, valuation restatements and double-counting checks. Use the [testing baseline](TESTING_BASELINE.md) to target existing behavior.
4. Use this baseline as discovery input to Spec Kit or harness engineering. The acceptance criteria for a Zakat specification remain open until policy and ownership decisions are validated.

The [baseline](BASELINE.md) indexes all thirteen requested documents. The [recon manifest](_discovery/recon-manifest.md) records targeted source coverage, and the [traceability index](_discovery/traceability-index.md) maps findings to evidence. Stakeholder interview, runtime checks and Zakat implementation were outside this code-only pass.
