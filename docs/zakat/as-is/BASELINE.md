# Sure AS-IS baseline

> **Last updated:** 2026-12-05  
> **Scope:** Repository snapshot, evidence boundaries and onboarding index for the FTS Hackathon Zakat discovery.  
> **Mode:** code-only  
> **Status:** Code-derived mechanics. Stakeholder intent and Zakat policy remain open in the [assumptions register](_discovery/assumptions-register.md).

## Snapshot

- Branch `main`, commit `fc05655241c5e77784a5c0d7409d58169d0cde19`. Initial status showed no tracked changes and two pre-existing untracked paths, `.agents/` and `skills-lock.json`. Git was used for snapshot identity and repository inventory.
- Sure is a self-hostable personal finance application. Individuals and families can maintain accounts, review transactions and holdings, and use reports, budgets, bills and goals. Account ownership and sharing narrow viewer access within each family. [README.md lines 23–48](../../../README.md#L23), [config/routes.rb lines 493–538](../../../config/routes.rb#L493), [config/routes.rb lines 581–672](../../../config/routes.rb#L581), [app/models/account.rb lines 121–187](../../../app/models/account.rb#L121).
- Static review covered source, schema, manifests, tests and selected existing guidance. Runtime behavior, deployment configuration, provider availability and database contents were outside this pass. Coverage is full for the scoped financial, identity, UI, AI and testing slices, map only for individual connector internals and ancillary administration or hosting, and excluded for secrets and live data. The [coverage ledger](_discovery/recon-manifest.md) gives the inspection depth and exclusions.

## Read by task

| Question | File |
| --- | --- |
| What runs and where does it live? | [Architecture](ARCHITECTURE.md), [Project structure](PROJECT_STRUCTURE.md) |
| What data exists and how is it computed? | [Database schema](DATABASE_SCHEMA.md), [Business logic](BUSINESS_LOGIC.md), [Data flow](DATA_FLOW.md) |
| What does the application already provide? | [AI](EXISTING_AI.md), [UI components](UI_COMPONENTS.md), [Reusable services](REUSABLE_SERVICES.md) |
| Where could a later feature fit, and what needs validation? | [Integration points](INTEGRATION_POINTS.md), [Testing baseline](TESTING_BASELINE.md), [Risks and unknowns](RISKS_AND_UNKNOWNS.md) |
| What did discovery establish? | [Discovery summary](DISCOVERY_SUMMARY.md), [Traceability index](_discovery/traceability-index.md) |

## Working glossary

| Term | Meaning in this checkout |
| --- | --- |
| Family | Tenant owning users, accounts, imports, budgets and goals. [Family lines 41–66](../../../app/models/family.rb#L41) |
| Accountable | Delegated subtype behind an account, such as depository, investment, property or loan. [Accountable](../../../app/models/concerns/accountable.rb#L1) |
| Entry | Dated, currency-bearing record delegating to an underlying transaction, trade or valuation. [Entry lines 30–45](../../../app/models/entry.rb#L30), [Entryable](../../../app/models/entryable.rb#L1), [schema entries](../../../db/schema.rb#L697) |
| Balance | Dated account amount. The schema also stores cash and non-cash components. [schema balances](../../../db/schema.rb#L251) |
| Holding | Dated position in a security with quantity, price, currency and account. [schema holdings](../../../db/schema.rb#L1207), [Holding lines 16–19](../../../app/models/holding.rb#L16) |
| Financial inclusion | Viewer-specific scope that includes owned accounts and shares with `include_in_finances` enabled. Reports can apply additional exclusions. [Account lines 179–188](../../../app/models/account.rb#L179), [IncomeStatement lines 217–224](../../../app/models/income_statement.rb#L217) |
| Goal pledge | Goal/account-linked funding intent with a stored amount, currency, state and optional matched entry. [schema goal pledges](../../../db/schema.rb#L1123), [GoalPledge](../../../app/models/goal_pledge.rb#L1) |
