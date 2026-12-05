# Recon manifest

> **Last updated:** 2026-12-05  
> **Purpose:** Snapshot inputs and scope for later freshness checks.

- Branch `main`, HEAD `fc05655241c5e77784a5c0d7409d58169d0cde19`. Initial worktree had pre-existing untracked `.agents/` and `skills-lock.json`, with no tracked modifications.
- First discovery run. Git, ripgrep, PowerShell, and three isolated source scouts were available. The structural map came from Gemfile, package and runtime manifests, Rails routing and database schema. Text search and targeted file reads traced call sites and representative tests. No runtime graph, Rails boot, AST or LSP inspection was used.
- Code-only. Scope excluded credentials, secret values, real financial data and generated or vendored material. No provider traffic, database commands, setup or tests ran.

## Coverage ledger

Depth describes the scoped slices below. Full means models, contracts, hotspots and representative test source were examined for the slice. Tests were not executed.

| Area | Paths and principal evidence | Depth | Outputs |
| --- | --- | --- | --- |
| Stack and topology | `Gemfile`, `package.json`, `Dockerfile`, `compose.example.yml`, Rails and Sidekiq config | full | Architecture, Project structure |
| Identity, API and tenancy | `config/routes.rb`, `app/controllers/concerns/`, `app/controllers/api/v1/base_controller.rb`, `app/models/account.rb`, `app/models/user.rb` | full | Architecture, Testing baseline |
| Accounts, entries and balances | `app/models/account/`, `app/models/entry.rb`, `app/models/balance/`, `db/schema.rb` | full | Schema, Business logic, Data flow |
| Provider and import lifecycle | `app/models/concerns/syncable.rb`, `app/models/sync.rb`, `app/models/family/syncer.rb`, `app/models/account/provider_import_adapter.rb`, `app/models/import.rb`, `app/jobs/` | full | Architecture, Data flow |
| Securities, holdings, investment returns and FX | `app/models/holding/`, `app/models/investment_statement.rb`, `app/models/portfolio/`, `app/models/exchange_rate/`, `lib/money.rb` | full | Business logic, Schema, Reusable services |
| Debt, bills, reports, budgets and goals | `app/models/{loan,credit_card,recurring_transaction,budget,goal,balance_sheet,income_statement}.rb` and associated controllers, helpers and jobs | full | Business logic, Schema, Data flow |
| Frontend | `app/views/`, `app/components/DS/`, `app/javascript/`, `app/assets/tailwind/`, `config/locales/` | full | UI components |
| AI routing, chat and classification | `app/models/ai/`, `app/models/assistant/`, `app/jobs/assistant_response_job.rb`, `app/models/provider/` | full | Existing AI |
| Tests and CI | `test/test_helper.rb`, domain/controller/system test paths, `spec/` and workflow manifests | full | Testing baseline |
| Individual connector internals and ancillary administration/hosting features | Provider item routes and directories, administrative and hosting configuration | map only | Architecture |
| Secret files and live financial data | Credential stores, user data, live databases, provider responses | excluded | Baseline |

## Existing documentation inputs

Root README and repository guidance, and the architecture, guide index, testing, goals, AI pipeline, UI, provider, design-system, feature-gating and hosting guidance relevant to the cited areas were used for orientation. The checked claims and discrepancies are in [working state](discovery-state.md) and the [register](assumptions-register.md). Unrelated hosting or external wealth-harness material was outside the targeted source review. The [traceability index](traceability-index.md) enumerates the source excerpts backing the output. Freshness comparison is not applicable to this first snapshot.

## Verification and disposition

The link audit checked all thirteen deliverables and indexed 118 source-backed claim blocks. It resolved local targets and verified cited line bounds against the checkout. The Markdown audit checked table structure, code fences and date stamps. A scan of the generated material found no common credential signatures. Source checks corrected the investment-contribution classification, the analytics exclusion list and the scope of the RubyLLM guide. The register records the three discrepancies and their reconciliation state.

The baseline is ready as input to stakeholder discovery and specification. Runtime behavior and suite health are unverified. Individual connector internals, mobile/desktop and deployment internals were mapped from entry points and manifests. The two audit files and two local resume files remain untracked under this root. The discovery entry point is BASELINE.md. No agent-file or root README edit was authorized.
