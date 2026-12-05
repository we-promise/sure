# Sure Zakat — Unified Feature Requirements (Stage 2)

**Status:** Candidate specification for team approval; planning input, not authorization to implement. **Confirmed team decision:** Hanafi-only methodology. All other policy choices identified below remain proposals or open unless explicitly approved by the team in a dated decision log. The research is not a final fatwa. Do not fabricate approvals, financial data, or religious rules.

## 1. Mission and source hierarchy

Extend the existing Sure Rails application with an integrated, explainable, individually scoped Zakat al-Mal assessment. Read real existing financial records; show expected Zakat and the rule/reason for each contribution; update results after add, edit, delete and import (including historical records). Monthly breakdown is optional. Preserve all existing behavior and permissions. Submit a public fork branch containing code, migrations, tests and docs under `docs/`; live demo up to five minutes covering research, product and architecture. Portal window: December 5, 2026, 08:00–10:00 Asia/Hebron; resubmit after a new push because submission pins a commit.

Read the following in conjunction with `CODEX_01_PLANNING_PROMPT.md`. Paths relative to `docs/zakat/`:
- `as-is/BASELINE.md`, `DISCOVERY_SUMMARY.md` first; then `ARCHITECTURE.md`, `PROJECT_STRUCTURE.md`, `DATABASE_SCHEMA.md`, `BUSINESS_LOGIC.md`, `DATA_FLOW.md`, `EXISTING_AI.md`, `UI_COMPONENTS.md`, `REUSABLE_SERVICES.md`, `INTEGRATION_POINTS.md`, `TESTING_BASELINE.md`, `RISKS_AND_UNKNOWNS.md`.
- `as-is/_discovery/assumptions-register.md`, `discovery-state.md`, `recon-manifest.md`, `traceability-index.md` (17 discovery documents total).
- `research/zakat_hanafi_en.md`, `stage_1_product_user_flow_zakat.md`, `# Partner 3 — Stage 1 Research Outp.txt` (three research inputs).
- `planning/zakat_hanafi_rules_for_codex.md`, `stage_2_zakat_feature_plan.md` (earlier candidate drafts, retained for context; this unified file supersedes conflicting planning suggestions, not source evidence).

The pinned AS-IS revision is main / `fc05655241c5e77784a5c0d7409d58169d0cde19`. Source code at the verified current checkout governs claims about Sure; the original research governs what religious claims may be proposed; explicit team approval governs product scope and disputed policies. Hackathon and preservation constraints are mandatory. Record conflicts rather than silently resolving them. Discovery reviewed code and test declarations, not runtime, live providers, database or passing tests. Partner 3 reports successful local Docker startup and synthetic demo generation, not proof of current suite health. Do not redo discovery from scratch; verify drift and relevant cited paths.

## 2. Non-negotiable additive constraints (NFR)

- NFR-01: Maintain the Rails monolith, Active Record, PostgreSQL, Sidekiq, ERB/Hotwire/Turbo/Stimulus, Tailwind, ViewComponent and Minitest/Capybara conventions. Read AGENTS.md, README and relevant local guides. No new framework, provider, AI, database engine or dependency upgrade.
- NFR-02: Existing finance data and services are read-only to Zakat. Do not alter their financial semantics, auth, report scopes, signs, balance materialization, transfers, sync, imports, loans, goals, budgets, existing APIs or behavior. No monkey patches, broad refactors, legacy callbacks or new sync hooks without separate explicit approval.
- NFR-03: Add isolated Zakat models/domain collaborators/controllers/views/tests/docs and reversible additive migrations; no destructive SQL or modifications to old migrations, tables/columns or constraints. Existing-file edits limited to individually reviewed additive navigation/routes/localization and generated schema changes. List exact paths and justification before approval. New FK behavior must not prevent existing account/user deletion or expose orphaned private data; verify lifecycle with tests.
- NFR-04: Never edit, delete, skip, weaken, replace or bypass legacy tests/fixtures to pass checks. Establish executable baseline and compare results on the same base/environment. Record pre-existing failures separately; do not hide unrun tests. Add new tests only. No destructive commands or real financial data; isolate dev/test databases and ports, including worktrees.
- NFR-05: Use existing authorization and family tenancy. Scope all lookups, writes, nested IDs, history and cached outputs to effective authenticated user, then separately verify beneficial ownership. Do not disclose other users' account data, including in warnings, logs or saved snapshots when access is revoked. Do not equate accessible, finance-included and owned.
- NFR-06: Calculation deterministic, independently testable, decimal arithmetic; no float money, no AI decisions, no network from pure engine. Track input dates, original currency, rate/date/source, policy version and reason codes. Reject invalid values, unknown is not zero. No outbound Zakat AI/MCP, provider or telemetry changes in initial scope.
- NFR-07: No commit, push, merge, destructive operation or application code modification during initial planning. After plan approval, implement incrementally; commit/push only on explicit team authorization. Preserve untracked user work and existing discovery files. Do not overwrite existing project files when copying context.

## 3. Functional requirements and release scope

P0 is a **proposed first release** to approve, not a claim of implemented support. P1/P2 are conditional. Never claim an entire school is supported; show unsupported/review categories and explain missing inputs. A partial estimate must say it covers only the known supported subset. Mandatory historical recalculation is P0, even if chart, automatic Hawl detection and payment tracking are deferred.

| ID | Requirement | Priority | Acceptance summary |
|---|---|---|---|
| FR-01 | Dedicated authenticated Zakat page and setup | P0 | Accessible through approved minimal navigation; Hanafi method, assessment date, currency, threshold and Hawl fields; no new external app |
| FR-02 | Read existing financial data automatically | P0 | Authorized account candidates, dated balances, native currency, sync state; no duplicate entry of existing balance |
| FR-03 | Review asset eligibility and ownership | P0 | Confirm personal/third-party/joint share, purpose, lawful portion and classification; ambiguous items visibly need review; no changes to source ledger |
| FR-04 | Monetary calculation | P0 | Owned lawful depository cash, savings, cash within investments where reliably separable; approved grouping, Nisab, Hawl, same-kind income and qualifying debt; one deterministic result |
| FR-05 | Personal/rental/operating asset classification | P0 | Exclude confirmed personal/operating property and rental asset itself, include eligible retained rent once in cash; unsupported resale/receivables review |
| FR-06 | Dated FX and pricing | P0 | Common currency; validated dated positive rates, provenance, missing/stale/unsupported cases flagged; no parity or future fallback |
| FR-07 | Explainable assessment | P0 | Amount/partial estimate, eligible gross, deductions, net, threshold, rate, Hawl status, date, source, inclusion/exclusion/review reason per item, clear warnings; no false due/zero |
| FR-08 | Recalculation | P0 | After actual existing sync, add/edit/delete/import and backdated changes reflected in affected date estimates; pending or failed sync visible; prior recorded obligations not silently erased |
| FR-09 | Security, tests, docs | P0 | Unauthorized records unavailable; new tests and regression evidence; sources, assumptions, supported and unsupported cases documented |
| FR-10 | Precious metals, trading shares, trade/resale goods | P1 conditional | Explicit approved policies and available dated inputs, grouping, no double-counting; rule-specific tests |
| FR-11 | Historical/monthly chart and automatic Hawl discovery | P1 conditional | Separate monthly annual estimates, gaps not zero, complete historical evidence for automatic Hawl; no monthly sum |
| FR-12 | Confirmed assessments, revisions and payment tracking | P1 conditional | Immutable versioned evidence; confirmed intentional payments linked once; distinguish estimated, due, paid and remaining; never create ledger movements automatically |
| FR-13 | Off-platform manual assets | P1 conditional | Zakat-only dated entries, unique identity and ownership, explicit non-duplication with existing records |
| FR-14 | Long-term shares, complex debt receivables, crypto/funds/pensions/bonds/sukuk, crops and livestock | P2 conditional | Separate approved method and test matrix; no universal 2.5% or Hawl; otherwise explicit review |

### User flow
1. Open Zakat from proposed dedicated sidebar entry. First time, show methodology/limitations and setup; later show freshest assessment or review state.
2. Confirm assessment subject, reporting currency, approved threshold basis and dated price/source, confirmed lunar start and anniversary/continuity if known. Never infer religious eligibility from app account creation or age.
3. Automatically load accessible financial candidates. Review ownership percentages and purpose, remaining prohibited/entrusted amounts, qualifying debt and missing facts. Provide separate included/excluded/review rows. Do not change an existing financial account when saving Zakat metadata. Allow user to revisit settings.
4. Read validated as-of snapshot, normalize, deduplicate and calculate through pure Hanafi engine; distinguish completeness from eligibility and payment. Display explanation, exact assessment date and warnings. Provide empty, loading/sync, error and incomplete states.
5. On financial change read the fresh synchronized records (proposal: calculate on page request, refresh through verified native pattern when sync completes). Historical date selector may show supported as-of estimates; do not use today's values for prior dates. If data is incomplete show limitations. Confirmed history/payments are only shown if that functionality exists; do not display fake paid=0.
6. Optional independent month-end estimates, confirmed assessments/payment records and manual items only after core vertical slice is tested and approved. No AI or external sharing.

## 4. Source mapping and implementation boundaries

| Input / candidate interface | Required Zakat behavior |
|---|---|
| `Current.accessible_accounts`, `Current.finance_accounts`, `Current.accessible_entries` | Verify current methods and scope before child reads. Use access as security boundary, not reporting inclusion as eligibility. Confirm share/owner separately. |
| `Account`, `Balance`, `Valuation`, `Entry` | Read account type and exact dated closing components and coverage. Depository is the delegated cash type in discovery. Respect manual forward vs linked reverse anchors, pending/future/split-parent handling and account lifecycle. Do not reconstruct a second ledger or assume every old edit changes today's provider anchor. |
| `Holding`, `Holding::PortfolioSnapshot`, `Security::Price`, `InvestmentStatement` | Current snapshot may not be historical. Read dated cash + holding components once, no account-total duplication. Check effective dates and completeness; do not use latest row as historical truth. |
| `Money#exchange_to`, `ExchangeRate.rates_for`, `ExchangeRate.find_stored_rate` | Candidate helpers; some allow later dates, backfill/provider fallback or stale data. Validate source/date/positive rate in a Zakat wrapper before explicit-rate conversion. Same currency needs no FX. Missing-rate behavior of upstream materialization (entries may drop, holdings may use parity) can already contaminate balances; flag material evidence gaps rather than just validating the final conversion. Never alter core fallback. |
| `BalanceSheet`, `IncomeStatement`, `InvestmentStatement` | Patterns/reference only; net worth, report exclusions, profit and budget totals are not Zakat bases. |
| `Loan`, `CreditCard`, `RecurringTransaction`, `RecurringOccurrence` | Candidate dated evidence for liability/principal/payment; no automatic qualification, no scheduled bill/loan double deductions, no interest or repaid amounts. |
| Goals, allocations, transfer links | Not new assets. Transfers within same beneficial ownership do not reset Hawl; verify mismatched dates/FX or ambiguous ownership rather than blindly assuming. |
| `Syncable`, `SyncJob`, `ImportJob`, `Balance::Materializer`, `Account::Syncer` | Observe existing lifecycle and fresh reads; preserve all writers and core sync. Demonstrate real historical data changes and stale handling without mutating finance code. |
| `DS::Card`, `DS::Section`, `DS::DetailRow`, `DS::Table`, `DS::Tabs`, `DS::Alert`, `DS::Pill`, `DS::EmptyState`, `DS::Disclosure`, `DS::Dialog`, `DS::Button`, money fields | Reuse existing components, localization, currency formatting, accessible form/error patterns. Verify exact APIs against code. No unrelated redesign. |
| `Assistant::Builtin`, `Assistant::Responder`, `Assistant::Function`, `AssistantResponseJob`, `Ai::Router`, `Ai::Consent`, provider registry and MCP | Read discovery, verify relevant privacy boundary; do not register a Zakat function or expose data. Shared assistant/MCP registry can expose both surfaces. Not required for deterministic calculation. |

D-01: investment contribution expense classification is family-setting dependent. D-02: analytics exclusion list includes `one_time`. D-03: routed AI uses new transport while legacy chat retains provider-registry lookup. Verify against checkout, document discrepancies; do not repair upstream docs/code as part of Zakat.

## 5. Decision register (A-01 to A-10)

Only explicit approval can close decisions. Store owner, exact decision, rule/source link, example, date and status in `to-be/DECISIONS.md`. Use `needs_review`/unsupported for unapproved cases. Before implementation approve the concrete P0 policy and contract; if unable, narrow scope or return an explicitly conditional estimate. Do not make policy decisions by guessing from a school label.

| ID | Proposed decision / open question | Status |
|---|---|---|
| A-01 | Individual assessment; confirm beneficial ownership and legal capacity, allow confirmed shares only if approved, recheck access at all reads; no household aggregate | Proposed, privacy/product review |
| A-02 | Hanafi only confirmed; 2.5% for supported monetary lunar-year wealth per research. Exact fiat Nisab basis (gold/silver/lower), weight convention (85g/595g in research), quote source, asset grouping, essential needs, Hijri approach, rounding and endpoint/depletion interpretation need approval. Manual dated prices and confirmed lunar anniversary proposed. | Partially resolved, domain approval required |
| A-03 | P0 scope FR-04/05; classify all relevant assets; conditional metals/trade/complex assets; no silently omitted material amounts | Proposed; classification/aggregation policy open |
| A-04 | Qualifying user-confirmed dated remaining principal deduction only under approved rule; choose exact long-term debt policy, card and obligation treatment, allocation and essential-needs rules; no interest/duplicates | Open, domain approval |
| A-05 | Use family/user date convention verified in code; exact assessment-day facts and approved freshness thresholds, no future/parity fallback; missing inputs review | Proposed, staleness/timezone/provenance approval required |
| A-06 | Live derived estimates first; P1 versioned confirmed assessments and payment allocations, privacy/retention and access after revocation specified if enabled; no automatic erasure of past obligations | Proposed, product/privacy approval |
| A-07 | Manual Zakat metadata P0; independent off-platform assets conditional P1; cannot duplicate ledger balances | Proposed |
| A-08 | Dedicated sidebar page, existing DS; decide preview gating/visibility and exact additive integration paths | Proposed |
| A-09 | Verify boot, runtime env and baseline suite in isolated DB; record commands/counts, existing failures, unrun checks | Unverified, technical owner |
| A-10 | No runtime AI, external MCP or new outbound data; Codex used for development only | Proposed, product/privacy approval |

## 6. Proposed shared contract (freeze after verification, before parallel work)

Names are conceptual, not confirmed APIs or schema. Prefer namespaced Ruby collaborators under existing conventions. Controller authenticates and calls adapter; adapter reads/validates source facts and persists only Zakat metadata; pure engine calculates; view renders result without arithmetic. Single owner for each file. Record precise types, nullable fields, enums, ownership of each transformation, version and examples in `to-be/DATA_CONTRACT.md`.

```text
AssessmentInput:
  assessment_date, currency, policy_id, rule_version
  policy { nisab_basis, weights, dated_quotes, debt_policy, grouping_policy, rounding, calendar }
  eligibility { capacity_confirmation, hawl_start, lunar_anniversary, continuity_confirmation, provenance }
  items[] { source_key, component_key, source_type, as_of, source_amount, original_currency,
            ownership_share, confirmed_owned_exclusions, classification, purpose,
            normalized_amount, fx_rate, fx_date, fx_source, evidence, data_state }
  liabilities[] { source_key, obligation_key, as_of, remaining_attributable_principal,
                 confirmed_eligible_amount, currency, normalized_eligible_amount, evidence, data_state }
  history { date_snapshots, coverage, dated_policy_facts }
  sync_state, warnings[]
AssessmentResult:
  assessment_date, currency, policy_id, rule_version, completeness, eligibility_status, payment_status
  gross_eligible, eligible_deductions, net_zakatable, nisab, rate, estimated_amount, confirmed_due_amount
  anniversary, groups[], breakdown[] { source_key, component_key, source_amount, included_amount,
                 classification, reason_code, data_state, as_of, rule_id, provenance }
  warnings[] { code, severity, authorized_source_key, explanation_key }
```
Use exact decimal inputs/outputs; nullable unknown, never zero sentinel. Adapter normalizes currencies using validated rates and carries provenance; engine applies ownership/exclusions and grouping/deductions exactly once (confirm in contract). Liabilities use deduplicated underlying obligation IDs. Monetary group rate is 0.025 only under approved policy; in-kind quantities and units separate. An incomplete result may return supported subtotal, but definitive `due`, `below_nisab` or `paid` cannot hide critical uncertainty. Preserve source IDs internally, not in unauthorized UI/logs. Proposed tables: user-owned Zakat profile, date-effective classification/ownership and dated assessment inputs, optional assessment revisions/payments. Use UUID/decimal conventions verified in schema, unique constraints, tenant validation, safe FK lifecycle, reversible migrations. Do not add a global `zakatable` field to Account. Avoid duplicate ledger rows and persisted derived live totals.

## 7. Parallel plan and acceptance tests

One shared `feature/zakat` integration branch and approved contract first, then `zakat/ui`, `zakat/rules`, `zakat/data` from same agreed base. No automatic git actions in first prompt. Assign exact file owners and dependencies in TO-BE. One editor (data partner) for shared schema/contract; UI owns approved route/sidebar edits; rules owns engine/reason codes. No shared edits without coordination. Mock fixtures are for tests/dev only, never production data. Integrate thin real-cash slice early before P1.

| Partner | Owns | First independently testable deliverable |
|---|---|---|
| 1 Product/UI | New controllers/views/components/locales, approved navigation/routes, UI/request tests, demo | Setup, review and result views using agreed mock result, including warnings, auth and empty/sync states |
| 2 Rules | Pure Hanafi engine/policy validation, rule IDs/reasons, unit tests, religious docs | P0 examples and edge cases with approved input/output, no DB/network/UI dependency |
| 3 Data/Integration | Read-only adapter, dated FX/history/sync, new persistence/migrations, integration/auth tests, regression evidence | Real authorized cash snapshot with date/FX/provenance, isolated DB, verified source paths; owns final integration |

Required acceptance cases (hypothetical threshold/prices; use approved policy and verified fixture semantics):
- AC-01 (FR-01/03/07): Setup and review save only scoped Zakat inputs; complete results show explainable reasons; unknown ownership, purpose, price, legal eligibility or missing critical facts show review, not false zero.
- AC-02 (FR-04): Cash 12,000, threshold 8,000, no debt, confirmed conditions => 300; exact threshold 8,000 => 200; 7,999 => zero only if complete. 12,000 less 2,000 remaining prohibited interest => 250 if eligible; threshold never deducted. Test rounding after approved precision.
- AC-03 (FR-04): Start 10,000, dip 6,000, end 10,000, fixed threshold 8,000 => 250 if completed lunar Hawl and no depletion. Verified complete depletion differs from missing data or net-after-debt zero; test contradictory/insufficient history, future due date and prior years. Same-kind retained new income joins active Hawl (8,000 + 2,000 + 2,000 => 300). Do not assume first transaction is start.
- AC-04 (FR-04/05): Personal home/car excluded; rental building excluded, retained eligible rent counted once; resale intent unknown => review. Loan+bill+payment not three deductions. 20,000 less confirmed qualifying debt 5,000 => 375; 12,000 less 5,000 => below 8,000 threshold. Reject interest, invalid and already settled deductions.
- AC-05 (FR-02/06): Same-owner transfer 4,000 between accounts preserves total 10,000; split/report-exclude/goal allocations/future entries do not duplicate or create wealth. Investment 15,000 = 3,000 cash + 12,000 holdings, not 27,000. Mixed-currency dated positive conversion; missing/future/stale rate and compromised source balance => review.
- AC-06 (FR-08): Real Sure add/edit/delete/import including backdated expense on manual account with verified opening anchor. 10,000 => 250; 2,000 historical expense before assessment => 8,000 => 200 after sync, assuming fixed threshold 5,000 and confirmed conditions. Verify historical row, edit/delete/import separately and pending sync state; provider reverse anchor may differ and must not be falsified. If saved assessments/payments enabled, preserve revisions and allocations.
- AC-07 (FR-09): Cross-family and same-family private/revoked access denied for reads/writes/history; tampered IDs cannot access other's data. Existing account deletion and existing workflows unaffected. New migrations apply/rollback in disposable DB.
- AC-08 (FR-09): Compare test files and results against baseline; run targeted balance/materializer, mixed-currency, account/share, import/transactions and investment regressions, full Rails suite and applicable system/lint/security checks using verified commands. Report actual pass/fail/error/skip counts and limitations. No legacy test/fixture changes. Use Minitest, Capybara, fixtures and mocking conventions.
- AC-09 (FR-10–14 if enabled): Tests for every additional approved rule and boundary, historical quote gaps, no monthly sum, payment dedupe and revision preservation, unsupported categories not treated as zero. Do not claim supported without tests and source mapping.

## 8. Delivery and planning gate

Before any code, produce the 14 numbered outputs in the planning prompt, including inventory, drift, source verification, gaps, integration architecture, mapping, proposed DB/file allowlist, security, decision log, tasks, regression plan and acceptance traceability. Keep `docs/zakat/as-is/` immutable. Present concise plan and unresolved blockers for team approval. Do not duplicate planning in three independent Codex sessions. Use installed Spec Kit or equivalent only if available and compatible with output paths; no installs or dependency changes without approval.

After explicit approval, work in small increments: real cash slice, P0 completion, integration/security/history regressions, optional features only if stable, docs/demo. Record exact commands/results and review diff against agreed base. Final docs must state supported rules and source links, approved assumptions, known limits, data flow, testing evidence and demo instructions; don't claim features not implemented. Public repo must not contain secrets or real financial records. Demo: research, live real-data calculation + historical update, architecture/tests, limitations; <=5 minutes. Submit first working version in portal, resubmit after final push before close.

## 9. Detailed Hanafi executable rules (retained from earlier rules handoff)

The appendix below preserves the earlier rule conversion, including all ten research topics, examples and conditional cases. If priorities or instructions differ, sections 1–8 above govern planning. All conditional policies still require approval; the appendix is not a new independent religious authority. Source URLs and limitations are in the original Hanafi research. No external sources were revalidated for this compilation.

# Hanafi Zakat — executable rule specification for Codex

Status: Stage 2 proposed implementation contract; not a fatwa or approved final religious specification. Source of religious rules: `zakat_hanafi_en.md` (sections referenced below). Product constraints: `stage_1_product_user_flow_zakat.md`. Technical constraints: Partner 3 Stage 1 Research Output. Read the originals alongside this specification. Example amounts/prices are hypothetical. Do not silently choose a disputed ruling. Keep rule version and provenance in outputs and docs. Do not represent contemporary financial policies as statements of Abu Hanifa.

## 0. Policy gates and global invariants

- FIX `madhhab = hanafi`; do not implement other schools.
- REQUIRE a team-approved fiat Nisab basis (`gold`, `silver`, or `lower_of_both`); require dated prices and weight convention. 85g gold and 595g silver are common approximate standards from the research, not automatic universal constants. Without an approved policy return `needs_review`.
- REQUIRE a documented monetary aggregation method for mixed cash, gold/silver, trade assets and receivables. Do not independently check each bank account against Nisab. Do not assume the monetary grouping is applicable to agriculture/livestock.
- REQUIRE a team-approved debt policy (including long-term principal/installments, essential needs and allocation), metal/alloy policy, investment policy, and any other policy needed for a supported category. Unapproved cases must be marked `needs_review`, not implemented by guesswork. A user-entered amount is an explicitly confirmed input, not proof of a religious ruling.
- REQUIRE assessment date, reporting currency, actual beneficial ownership, individual eligibility (including legal capacity), historical coverage and source timestamps where applicable. Read only accounts authorized for the current user and relevant to their ownership. Shared visibility is not ownership.
- USE decimal money arithmetic; apply explicit rounding once at presentation/payment boundary; never float. Reject invalid dates, percentages, quantities, nonpositive rates and impossible deductions. Do not silently coerce missing to zero. Record known subtotal separately from incomplete overall assessment.
- USE unique underlying source identities and component identities so one asset, liability or payment cannot be counted twice. Never add account totals to their component holdings, annual income to remaining cash, goals to balances, or settled payments to debts.
- USE as-of balances/holdings/FX, not current values for historical dates; exclude future financial events from past/current assessments. Stale/missing prices, missing historical balances, uncertain ownership or pending sync must be visible; never assert a complete result when material inputs are unknown.
- RETURN per-item amount, currency, date, classification, inclusion/exclusion/needs-review reason code, source reference, warnings, applicable rule and policy version. Keep calculations for distinct asset groups separate.
- Distinguish `estimated` (projection), `below_nisab`, `hawl_in_progress`, `due`, `overdue`, `paid`, `needs_review`. Prefer explicit completeness/eligibility/payment states internally rather than one mutually exclusive enum hiding facts. Missing critical inputs takes precedence over a definitive due/zero result. Keep confirmed obligations and actual payments separate from live estimates.

## R01 — Cash & bank accounts [P0; source §1]

- INCLUDE cash, checking, savings and remaining lawful owned funds, including foreign currencies.
- EXCLUDE funds belonging to others, entrusted funds and remaining prohibited interest. Do not exclude historical interest already removed, nor deduct disposal twice. Obtain confirmed attributable amount as of the assessment date; do not infer from merchant/category names.
- COMPUTE eligible owned cash from balance, ownership share, and confirmed excluded amounts attributable to that share; validate bounds and review ambiguity. Convert via existing dated FX.
- INCLUDE savings allocated to goals when otherwise eligible; goals are not separate assets. A report `Exclude` or `One-time Expense` flag is not a Zakat rule.
- DO NOT sum inflows or count internal transfers as new wealth. Combine qualifying cash in the approved monetary group; apply group-level debt/Nisab/Hawl and 2.5% once.
- TEST: 2,000 + 7,000 + 3,000 = 12,000; due 300 if all group conditions met. 12,000 including 2,000 remaining prohibited interest → lawful base 10,000 → 250 if eligible. Move 4,000 between owned accounts → total unchanged.
- Data: source account ID, dated balance, currency, ownership share, excluded owned amounts, historical coverage; transfer identity only when needed to resolve duplication/history.

## R02 — Nisab & Hawl [P0; source §2]

- CALCULATE metal threshold = approved grams × dated price per gram, converted to common currency on that date. For lower-of-both require both thresholds. Do not subtract Nisab from the base.
- For the supported Hanafi monetary group, evaluate net eligible wealth using approved debt/essential-needs policy at the start and end of the lunar Hawl. Use actual applicable threshold at each date, not today's price for both dates.
- When eligible wealth first reaches Nisab, start a Hawl if there is no active Hawl and history/ownership facts are verified. A temporary dip below Nisab alone does not reset an active Hawl. Confirmed complete depletion of the relevant wealth interrupts it; do not equate a net-after-debt zero, missing balance, account closure or transfer with depletion. If evidence is ambiguous return `needs_review`.
- At the lunar anniversary, assess the end threshold and Hawl conditions. If below Nisab, no new obligation for that period under the supported rule; resolve next Hawl from supported evidence/policy, not by erasing previous obligations. If endpoint policy, debt effect or asset changes are unclear, flag review.
- Determine anniversary using a verified Hijri calendar approach (354 or 355 days), or accept a user-confirmed lunar anniversary represented as a Gregorian date. Never use 365 days, hardcode all years to 354, or infer the start from first transaction/opening balance. In P0 allow user-confirmed start/anniversary and continuity with clear provenance; if historical evidence contradicts it, flag review. Do not claim automatic full history verification.
- Before due date show a projection and Hawl-in-progress status, not payable due. At/after due date use data from that anniversary, not current wealth to rewrite previous years.
- TEST: hypothetical fixed Nisab 8,000; 10,000 → 6,000 → 10,000 over a complete lunar year, without depletion → 250 if other conditions met. 12,000 with Nisab 8,500 → 300, not 87.50. Test exact boundary, zero/depletion vs missing, insufficient history, due date, multiple years, backdated threshold changes.
- P1: automated Hawl detection/replay using complete verified daily aggregate history, dated prices/FX and dated eligibility/classification facts. No daily queries per account per day; batch reads. If history insufficient, fall back to user-confirmed facts or review. Never overwrite earlier payments or erase an assessed obligation automatically.

## R03 — Gold & silver [P1 conditional; source §3]

- INCLUDE bullion and permissible personal gold/silver jewelry (Hanafi), subject to conditions. Jewelry held for resale is trade goods; personal diamonds/gemstones excluded as stones; resale diamonds are trade goods.
- REQUIRE metal, weight/unit, purity/alloy information, purpose, ownership, valuation date, price and approved aggregation/alloy policy. Do not count stone weight as metal. Mixed metals and predominant-gold alloys require approved handling.
- ONLY under a confirmed applicable purity valuation policy: pure grams = eligible metal grams × purity; value = pure grams × dated price. Example 120g 21K × 21/24 = 105g × 100 = 10,500 → 262.50 if aggregate conditions met. This is not a universal alloy ruling.
- Include a confirmed eligible value once (existing asset link or standalone Zakat-only record, never both). Combine gold/silver as prescribed by approved grouping policy; do not calculate independent Nisab thresholds per jewelry item.
- If method or metal info missing, show `needs_review`, not zero. TEST personal jewelry inclusion, stones exclusion, resale classification and duplicate linked asset prevention.

## R04 — Property & vehicles [P0 classification; P1 resale; source §4]

- REQUIRE confirmed purpose at acquisition, any purpose changes and ownership. Never infer intent solely from account type/name or sale listing.
- Personal home/car and operating/production equipment: exclude asset value. Rental property: exclude building/vehicle value; eligible rent remaining in owned cash enters cash group once. Unreceived rent/ownership timing requires approved policy/review.
- Trading/resale assets: include as-of commercial market value only if valid trade intent/Hawl requirements confirmed; original active trade Hawl may continue when bought with eligible trade funds. Merely selling a personal home does not establish trade inventory. Ambiguous purpose changes require review.
- TEST: personal home 100,000 → no asset-value contribution; eligible retained rent 12,000 → 300 if group conditions met; qualifying resale property 100,000 → 2,500 if group conditions met. Do not add rent receipts to balance again.

## R05 — Newly acquired wealth [P0; source §5]

- Add same-kind salary/gift/cash inheritance and ordinary trade profit to existing eligible active Hawl; no separate 354/355-day timer per paycheck. If no active Hawl, start when qualifying wealth reaches Nisab with reliable evidence.
- Transfer within same beneficial ownership does not create new wealth or a new Hawl; do not reset for normal cash-to-eligible-trade changes without checking rules. Uncertain source/spending allocation needs review when material.
- TEST: 8,000 at start plus retained 2,000 and 2,000 → end 12,000 → 300 if eligible. Trade capital 10,000 plus retained profit 3,000 → 325 if eligible; do not add profit again if embedded in asset value.

## R06 — Debts & receivables [P0 qualifying deductions; P2 receivable detail; source §6]

- Separate debts owed by user and debts owed to user. Do not treat a Bill forecast/budget as an actual debt. Use matched payment/remaining principal as evidence when available; no automatic whole-loan deduction.
- Subtract only confirmed qualifying outstanding amount as of the assessment date under approved policy. Reject interest, already repaid debt, unestablished future obligations and duplicate loan/installment/bill IDs. A deduction cannot exceed the supported attributable remaining principal. If long-term policy not approved, mark review; do not assume full principal or next month or 12 months.
- Monetary group net = max(0, eligible gross − eligible deductions), subject to approved allocation. Never double-deduct between asset groups. Below threshold means zero new obligation only when inputs and conditions are complete.
- TEST: 20,000 − 5,000 with Nisab 8,000 → 375; 12,000 − 5,000 → below Nisab. Settled debt cannot be deducted twice. A 300 loan installment matched to the same bill cannot become two deductions.
- Receivables: strong debts (cash loans/trade proceeds) may generate past-year Zakat with payment deferred until collection; intermediate debts (personal asset sale) and weak debts (dowry) have separate rules. Require origin, recoverability, receipt/partial repayment dates, prior obligations and policy. Do not apply one formula to all receivables. Recovery becomes cash, not simultaneous receivable plus bank balance.
- 10,000 recovered after three completed years → illustrative ~750 only if every annual base remains 10,000 and all conditions hold; prior Zakat may alter bases. Defer automatic receivable/arrears rules until approved and tested.

## R07 — Stocks & investments [P1 conditional; source §7]

- Separate investment-account cash from holdings. Use dated quantity × market price or trusted dated valuation. Never add holdings on top of full account balance. Cost basis and unrealized profit are not the trading Zakat base.
- Require purpose (trading / long-term income / unknown), policy ID and ownership. For approved trading-share policy include full eligible market value. For approved long-term policy include verified investor share of company Zakatable assets; if unknown, require an approved informed estimation method or mark review. Never universally assume 25% of market value.
- Company-paid valid Zakat on behalf of shareholder must not be duplicated; require evidence and approved treatment. Dividends already in cash must not be added again.
- ETF/fund, sukuk, bonds, retirement/restricted funds and crypto: separate policy required; mark review by default. For bonds do not mix prohibited interest with principal. Company with no zakatable assets: review received income under adopted contemporary policy.
- TEST: account 15,000 = cash 3,000 + holdings 12,000, never 27,000; trading 20,000 → 500; verified long-term eligible share 6,000 → 150 under grouping conditions. Stale prices/unknown intent → review.
- Source policy candidates in original file: IIFA resolutions 28 and 121. Team must approve before claiming supported contemporary policy.

## R08 — Business / trade goods [P1/P2 conditional; source §8]

- Include owned business cash, trade inventory at commercial due-date value, raw materials incorporated into products, finished goods and eligible receivables. Exclude operating premises, furniture, machinery, delivery vehicles as operating assets.
- Require valid trade intention/acquisition, trader type, history and dated market value; waiting for favorable price does not itself remove annual obligation if conditions met. Apply approved monetary group and debt allocation; no duplicate cash/inventory/receivables represented elsewhere.
- TEST: 10,000 cash + 30,000 stock + 5,000 qualifying receivable − 5,000 qualifying debt = 40,000 → 1,000; equipment 20,000 excluded. Receivable policy must be approved for this full example; otherwise review that part.

## R09 — Agricultural crops & fruits [P2 separate calculator; source §9]

- Do not apply monetary 2.5% or annual Hawl. Choose explicitly Abu Hanifa's opinion (no five-wasq minimum for covered intentionally cultivated crops) or the disciples' opinion (five wasqs and crop eligibility rules). Require approved crop exceptions and policy; do not assume school name resolves it.
- Under supported approved cases: natural/no significant cost irrigation = 10%; costly irrigation = 5%; equal mixed irrigation = 7.5% where applicable. Unequal mixtures require policy/review. Five wasqs = 300 sa' volume; no universal kg conversion.
- Require crop type, harvest quantity and unit, ownership, maturity/harvest date, irrigation method. Do not automatically subtract farming expenses or debts. Assess liability at applicable maturity, payment at harvest/readiness. Agricultural land not Zakatable merely because farmed. Later retained sale proceeds follow cash rules without confusing obligations.
- Return separate in-kind obligation (quantity/unit) unless approved monetary substitution policy and valuation provided. TEST 1,000kg wheat → 100kg / 50kg / 75kg; 100kg tomatoes → 10kg under Abu Hanifa opinion when eligible. Otherwise mark review.

## R10 — Livestock [P2 separate calculator; source §10]

- Require category, count history, grazing for most of Hawl, feeding method, purpose (milk/breeding vs work/trade), ownership, schedule and age/sex requirements. No cross-category Nisab and no 2.5% of herd value for in-kind livestock. Trade animals follow approved trade rules without overlapping duplication.
- Purchased fodder throughout year generally excludes livestock obligation; special horses, shared herds, deaths/births and count changes require approved Hanafi-specific rules. Do not reuse cash Hawl rules blindly.
- Conditional common schedules from research (not complete Hanafi schedule): sheep/goats <40 none; 40–120 one sheep; 121–200 two; 201–399 three; >=400 one per 100. Cattle <30 none; 30–39 one yearling; common schedule 40–59 one musinnah but Hanafi internal differences in 40–60 MUST flag review until approved; 60–69 two yearlings, 70–79 one each, 80–89 two musinnahs, 90–99 three yearlings, 100–109 two yearlings + one musinnah; thereafter 30/40 schedule only with approved exact rules. Camels <5 none; 5–9 one sheep; 10–14 two; 15–19 three; 20–24 four; 25–35 bint makhad; 36–45 bint labun; 46–60 hiqqah; 61–75 jadha'ah; 76–90 two bint labun; 91–120 two hiqqah; >120 needs Hanafi-specific review, no majority schedule fallback.
- Age definitions in research: bint makhad completed 1 year; bint labun 2; hiqqah 3; jadha'ah 4; tabi' 1; musinnah 2, subject to approved school-specific details. Do not auto-pay cash equivalent without approved conversion policy.
- TEST qualifying 100 sheep → one sheep; cattle disputed threshold and >120 camels → review. All thresholds need boundary tests before claiming support.

## R11 — Payments, eligibility and revisions [P0 state separation; P1 recording; source additional rules]

- Cash Zakat generally not due on minors/persons lacking legal capacity under this research; do not infer from app user age or apply to crops/livestock automatically. Unknown or special eligibility → review.
- Prior obligations remain distinct from live estimates. Preserve assessment version, due date, inputs and calculation reasons. Historical correction creates a revision/review, not automatic deletion of arrears or payments.
- Only confirmed actual Zakat payments with intention and assessment allocation reduce remaining amount. Ordinary charity, savings reservation or budget is not payment. Advance payment after Nisab can be allowed under conditions; require policy and allocation. Monetary substitution for in-kind generally permitted in Hanafi but require approved method before implementing.
- remaining = max(0, confirmed assessed obligation − valid linked payment allocations); overpayment/advance amounts tracked separately if implemented, not negative due. No duplicate transaction link or allocation beyond payment amount. If transaction later edited/deleted, flag reconciliation; preserve audit history. Payment recording is optional for hackathon; if absent, do not display paid=0 as verified fact.

## R12 — Recalculation & monthly estimates [P0 refresh; P1 monthly chart]

- Create a read-only Zakat calculation on fresh synchronized source data; do not mutate existing finance records. Add/edit/delete/import (including backdated records) must update affected live estimates after Sure's existing sync. Pending sync → show stale/updating/incomplete state, refresh through verified existing pattern. Test actual paths, not only calculator mocks.
- For past assessments re-read affected dates and version/review changes; preserve payment evidence. Do not overwrite confirmed inputs, payments or classifications silently.
- Monthly chart: independent annual estimates as of each month-end using historical balances, FX, prices, ownership, intent and deductions applicable then. Missing facts → gap/review, not zero. If using fixed illustrative assumptions, label projections. Never sum monthly annual estimates as cumulative due. Separate monthly saving suggestion (annual estimate / 12) from actual obligation.

## Implementation scope rule

P0 is the first release target, not proof of support. P1/P2 are conditional increments after P0 acceptance and policy approval. Expose all researched but unsupported categories as review/unsupported with reason; do not claim all Hanafi Zakat is supported. See `zakat_hanafi_en.md` for the complete research reference URLs and limitations. Copy applicable direct links and rule-to-source mapping into final `docs/zakat` documentation; distinguish source claims, team policies and unsupported cases. No external source was independently revalidated in this conversion.
