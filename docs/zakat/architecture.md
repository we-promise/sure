# R07 — Zakat system architecture

Status: Stage 1 design for team review; not a deployed calculation engine.
Scope: one person's monetary zakat, four Sunni schools, selected currency, dated evidence. Additional asset categories are recognized but never treated as zero merely because unsupported.

## 1. Decisions and existing integration

Use a Rails modular monolith, not four applications or a separate microservice. Keep Sure as the source of financial facts, and isolate zakat policy, evidence and results in a `Zakat` namespace. Do not change account balances or ordinary reports when assessing zakat. No new routes, jobs or migrations are introduced by this design delivery.

| Existing interface inspected on feat/zakat | Integration decision |
| --- | --- |
| `app/controllers/application_controller.rb`: Authentication, AccountAuthorizable, Pundit, `pundit_user` | Use the existing authenticated request boundary and add explicit zakat policies in implementation. |
| `app/models/current.rb`: current/true user, accessible accounts | Derive actor and family from server context; block impersonated assessment operations in MVP. |
| `app/models/account.rb`: family, owner, shares, entries and balances | Read only authorized records; access is not economic ownership. |
| `app/models/zakat/currency_converter.rb`: `convert(amount:, from:, to:, date:)` | Reuse exact-date directed rates and decimal amounts. Handle missing/invalid rate explicitly; provider provenance is not yet verified. |
| `app/models/zakat/asset_classifier.rb`: `new(assets:, currency:, madhhab:).call` | Reuse its four output groups and validate snapshot before calling. Do not duplicate classification in four calculators. |
| R04 `nisab_rules.md`, R06 `ownership_and_preferences.md` | Resolve reviewed dated nisab policy and explicitly confirmed dated economic ownership. |

References: [fork schema](https://github.com/danasamaro/sure/blob/feat/zakat/db/schema.rb), [account](https://github.com/danasamaro/sure/blob/feat/zakat/app/models/account.rb), [current context](https://github.com/danasamaro/sure/blob/feat/zakat/app/models/current.rb), [controller](https://github.com/danasamaro/sure/blob/feat/zakat/app/controllers/application_controller.rb), [R03](currency_rules.md), [R04](nisab_rules.md), [R05](asset_classification.md), [R06](ownership_and_preferences.md), [R02](rules/comparison_matrix.md). Branch-relative references may change; check the actual checkout before implementation.

## 2. Component architecture

```mermaid
flowchart TD
  UI[Future settings and assessment UI] --> CT[Authenticated Rails controller]
  CT --> AU[Zakat authorization and context]
  AU --> OR[Assessment orchestrator]
  OR --> FR[Financial data reader]
  FR --> DB[(Sure PostgreSQL facts)]
  OR --> OW[Ownership resolver]
  OR --> FX[Currency converter R03]
  FX --> DB
  OR --> NI[Nisab resolver R04]
  NI --> EV[(Reviewed source evidence)]
  OR --> AC[Asset classifier R05]
  OR --> RR[Rule registry]
  RR --> HA[Hanafi strategy]
  RR --> SH[Shafii strategy]
  RR --> MA[Maliki strategy]
  RR --> HB[Hanbali strategy]
  OR --> HW[Historical hawl engine]
  OR --> CE[Shared calculation engine]
  OR --> EX[Explanation builder]
  OR --> ZDB[(Versioned assessment records)]
  J[Future recalculation worker] --> AU
  CT --> OUT[Authorized result presenter]
  ZDB --> OUT
```

## 3. Proposed components and boundaries

Names below are proposed until R10 checks the existing skeleton and finalizes the interfaces. Keep the existing R03 and R05 classes rather than rename them without agreement. Rails Zeitwerk naming and paths must be checked locally at R11.

| Component | Proposed path / responsibility |
| --- | --- |
| AssessmentOrchestrator | `app/services/zakat/assessment_orchestrator.rb`: run one dated assessment, coordinate read/validation/policy/persistence. |
| AssessmentContext / AccessPolicy | `app/services/zakat/assessment_context.rb`, `app/policies/zakat/assessment_policy.rb`: server-derived actor, subject, family and authorized account scope. |
| FinancialDataReader / BalanceHistory | `app/services/zakat/financial_data_reader.rb`, `balance_history.rb`: authorized, date-bounded facts with completeness metadata; distinguish unknown from zero. |
| OwnershipResolver | `app/services/zakat/ownership_resolver.rb`: dated fraction or attributed amount, evidence and conflict checks. |
| CurrencyConverter | Existing `app/models/zakat/currency_converter.rb`; no duplicate adapter implementation. |
| NisabService | Proposed `app/services/zakat/nisab_service.rb`: reviewed policy, observation/publication and exact-date FX resolution. Provider ingestion is separate. |
| AssetClassifier | Existing `app/models/zakat/asset_classifier.rb`: classify normalized snapshot. |
| RuleRegistry / strategies | `app/services/zakat/rule_registry.rb`, `app/services/zakat/rules/{hanafi,shafii,maliki,hanbali}.rb`: versioned approved policy decisions, no database or network access. |
| HawlTracker / CalculationEngine | `app/services/zakat/hawl_tracker.rb`, `calculation_engine.rb`: historical continuity and shared arithmetic, no controller or provider dependency. |
| ExplanationBuilder / AssessmentWriter | `app/services/zakat/explanation_builder.rb`, `assessment_writer.rb`: safe reason codes, atomic persistence and replayable evidence. |
| Persistence | Proposed namespaced Rails models under `app/models/zakat/`, using explicit table names for R08 tables. |
| RecalculationJob | Proposed `app/jobs/zakat/recalculation_job.rb`: reauthorize subject, coalesce work, bounded retries and idempotent writes. |

Controllers remain thin. Data readers never accept a raw unscoped account collection from a request. Strategies are pure domain logic operating on validated immutable facts; provider I/O and writes remain outside them. Use dependency injection for testable lookup adapters, not arbitrary class names from the browser.

## 4. Strategy pattern

Use a fixed registry keyed by explicit school and reviewed rule version. Implement common monetary arithmetic once; four separate strategy implementations specify the permitted benchmark policy, continuity, newly acquired wealth, debt treatment, asset decisions and zakat rate. A strategy returns a decision with a stable reason and rule reference, or an unsupported/unreviewed result. Never fall back to another school, infer a school from country, or publish an unreviewed ruling. The R02 matrix and R04 policy review are the source of rules. A rule version is immutable once approved; code and rule-source digest are retained. No religious values are hardcoded by this design document.

Proposed internal capabilities (not R10's final API): `nisab_policy`, `classify_asset`, `hawl_decision`, `new_wealth_decision`, `debt_decision`, `rate_for`. Registry returns only reviewed strategies; unimplemented capabilities are explicit. Avoid dual classification authorities: the existing R05 classifier handles verified monetary scope; when strategies expand it, the classifier delegates to the strategy for rule decisions while remaining the single grouping layer.

## 5. Assessment data flow

```mermaid
sequenceDiagram
  participant U as User
  participant C as Rails controller
  participant A as Authorization
  participant O as Orchestrator
  participant D as Data readers
  participant R as Rules and engines
  participant P as Assessment storage
  U->>C: Request date and allowed preferences
  C->>A: Server actor and requested resource
  A-->>C: Authorized personal context
  C->>O: Context and validated inputs
  O->>D: Dated authorized facts
  D-->>O: Balances and ownership evidence
  O->>R: Normalize FX and classify; resolve nisab and hawl
  R-->>O: Decisions and missing evidence
  O->>A: Recheck access and input revision
  O->>P: Atomic result and provenance
  P-->>C: Assessment reference
  C-->>U: Authorized explanation or incomplete state
```

1. Validate active subject, supported school/currency, date, and reviewed rule policy. Preferences are personal; snapshot them.
2. Collect authorized account facts, normalized kinds, historical coverage and dated ownership. Use consistent cutoff/date convention; do not substitute current balance for missing history. Include disabled/historical records only when relevant and still authorized. Do not assume dashboard visibility means economic ownership.
3. Convert total balance at its valuation date via R03 and apply ownership once. Validate any already attributed amount for currency, evidence and consistency. R05 accepts `ownership_fraction` in [0,1] (not percentage); `attributed_balance` is in assessment currency. Use explicit asset currency even though existing classifier permits an omission. Do not pass unconverted balance as converted.
4. Preserve `included`, `excluded`, `unresolved`, `missing_data`; map both R05 unknown and unsupported cases to unresolved with distinct machine reason codes at R10. Verified exclusions alone may be excluded. One stable ID appears once. Duplicate IDs are invalid.
5. Resolve dated threshold using reviewed policy and provenance. Resolve hawl in a historical series, with reviewed Hijri date convention and rules; missing dates or uncertain threshold are not assumed to preserve or break continuity. R13–R14 implement the history and calendar.
6. Compute only when all required facts are verified. Use BigDecimal; no floats or premature rounding. Incomplete/unsupported/failed states have no confirmed due amount, not zero. A verified zero due is distinct. R10 decides field names, serialization and status semantics.
7. Persist immutable evidence and results together; recheck authorization and input generation at publish/read. Old result becomes stale on relevant changes; retain reproducibility subject to deletion policy.

## 6. Recalculation and reliability

Later R16–R17: after-commit change notification for entries, balances, account access, ownership, preferences, rules and source corrections. Determine earliest affected date and impacted subjects, invalidate affected results, enqueue deduplicated work and wait for synchronized balances. Persist a durable pending marker/outbox or equivalent recoverable mechanism so enqueue failure is repairable. Use a per-profile generation token and canonical input digest; jobs recheck current authorization and generation before publishing. Never reuse a cache keyed only by family. Bound historical range and paginate; do not hold database locks while doing network calls. Retry transient failures with capped backoff; missing evidence is a domain result, not an infinite retry.

## 7. Acceptance and handoff

- Same monetary fixture under each reviewed school dispatches to the intended version; unreviewed cases do not produce a confirmed number.
- Two family members with distinct shares receive independent personal totals; permission is not ownership.
- Missing FX, ownership, balance or nisab produces a meaningful incomplete result; exact zero stays distinct.
- Backdated change causes a new version, without silently overwriting the old assessment; revoked account access denies old details too.
- Existing Sure account/report features remain unaffected.
- R08 stores evidence; R09 defines enforcement; R10 agrees interfaces and resolves naming/serialization; R11 implements persistence/adapters; Stage 2 implements policy engines and integration. No claims of completed runtime tests here.

Open gates: approved fiat benchmark per school, fixing/holiday behavior, precise calendar/continuity policy, provenance verification for FX, historical balance correctness and R10 output contract. Keep those cases incomplete pending approval.
