# 06 — Shared implementation architecture (proposed)

Approve this architecture with [DECISIONS](DECISIONS.md), [DATA_CONTRACT](DATA_CONTRACT.md) and [09 ownership](09_FILE_OWNERSHIP.md) before writing feature code. Keep the Rails monolith and native domain collaborators in `app/models/zakat/`; no service framework, new dependency or independent ledger.

```mermaid
flowchart LR
  W[Authenticated Zakat controllers] --> P[User-owned Zakat inputs]
  W --> A[Zakat::AssessmentReader]
  F[Accessible finance records] --> A
  P --> A
  A --> Q[Zakat::SourceQuality and FxReader]
  Q --> I[Immutable AssessmentInput v1]
  I --> E[Zakat::Engine and approved Hanafi policy]
  E --> R[AssessmentResult v1]
  R --> V[Presenter and DS web views]
  S[Existing sync completion notice] --> W
```

Arrows from finance are reads. Metadata forms write only the four new tables. Existing ledger/import/provider/sync writers are untouched. No AI/MCP/public API entry points are added.

## Responsibilities and proposed interfaces

| New collaborator | Responsibility |
| --- | --- |
| `Zakat::Contract` | Shared versioned immutable value types and validation shape; Partner 3 owns implementation and contract document |
| `Zakat::Profile`, `DateInput`, `AssetInput`, `DebtInput` | User-owned preferences and exact-date confirmations, with native AR validations; no stored live totals |
| `Zakat::InputWriter` | Transactional scoped metadata writes, locked profile revision, nested ID authorization; guest denied; no finance updates |
| `Zakat::AssessmentReader.new(user:, requested_date:, observed_at:)#call` | Recheck effective user's access, resolve period dates, batch source/input reads, normalize and build contract. `observed_at` injected; family timezone resolved outside engine |
| `Zakat::SourceQuality` | Validate date coverage, relevant anchor/materialization evidence, upstream FX and sync coherence; never materialize or fetch |
| `Zakat::FxReader` | Positive finite stored-only rate at/before valuation date within approved tolerance, with row/date provenance. Exact same currency is identity |
| `Zakat::Policy`, `Zakat::Engine#call(input)` | Pure deterministic approved policy validation, ownership/lawful portion, category inclusion, grouping, debt, threshold/Hawl, statuses and breakdown |
| `Zakat::ReasonCodes` | Stable rule/data reason vocabulary; no translated copy or UI dependency |
| `Zakat::Presenter` | Format engine results for DS, translation keys and monetary precision; no recalculation in templates |
| `Zakat::AssessmentsController#show`, `ProfilesController#edit/#update`, `AssetInputsController#update`, `DebtInputsController#update` | Thin authenticated web boundaries; no API v1 changes. Settings update includes whitelisted profile and date inputs through writer |

These are proposed APIs, not discovered existing methods. Use `Current.user`/`Current.family` at request boundary, not `current_user`; pass user explicitly into new collaborators. Engine cannot reference Current, ActiveRecord, Date.current, Rails cache, clocks or network.

`Zakat::BaseController` suppresses inherited `sync_family` and `capture_daily_web_usage` callbacks only on its new routes, as proposed in10/A-10, while retaining authentication/CSRF and all existing pages' behavior. All metadata write bodies use a `zakat` root envelope, contingent on SEC-01 pre-logging redaction approval. Metadata update routes take an authorized source `account_id` and upsert the exact-date feature record; they do not require an annotation to exist on first setup.

## Snapshot, dates and quality

Read in a short read-only consistent DB transaction, with profile revision and accessible IDs captured; query source balances, bounded influencing entries/holdings, rates and sync records in batches. Do not lock or write financial rows. Compare sync fingerprints before/after and recheck authorized IDs before rendering. If a sync starts/completes during collection or source/input facts change, discard definitive computation and return `source_changed` review (one bounded retry permitted). Do not introduce caching in P0.

Selected date is not always valuation date: before confirmed anniversary show an as-of projection; on/after anniversary read the anniversary's dated facts for that specific period. Do not apply today's wealth to old obligations or infer missed years automatically. User-selected date and actual assessment date are both displayed. Start/end threshold and date inputs are separately required; no copying today's quote to start. P0 continuity is explicitly user-confirmed with provenance, not automatic Hawl discovery; contradictory reliable historical evidence wins review.

Exact native dated balance components are primary values. `SourceQuality` inspects the rows/anchors that can influence them, including linked reverse history after the selected date up to its anchor. It checks cross-currency entry explicit rates and stored rates, relevant holding conversions, provider observation dates and balance freshness relative to completed materialization. Current rate availability cannot prove which historical rate a previous sync used; timestamps, date evidence and anchor history must support the conclusion. There is no complete materialization provenance ledger in current schema. Where quality cannot be established, return `source_quality_unverified`. Do not reconstruct values, infer success from a completed sync, or claim complete history from row presence alone.

## Recalculation and user experience

GET computes fresh live output and writes no records. Existing finance writes queue native jobs; `Entry#sync_account_later` preserves earliest affected date, deletion queues account sync, and imports publish then family-sync. Zakat observes account pending/syncing/failed/stale states and historical coverage. No new callback or provider call is necessary.

Reuse native family sync toast and authenticated page refresh (verified in [04](04_REUSE_MAP.md)). Preserve selected date in URL; explicit Refresh works without automatic refresh and shows current state. During edits/dialogs native toast defers refresh. Never add private output to the family broadcast. Test actual completion/refresh in a new system test; do not assume static source evidence proves browser behavior.

UI states: first setup, no accounts, no supported cash, loading/updating, invalid input, failed/stale sync, partial supported subtotal, complete projection, complete eligible estimate, complete below threshold. Missing facts are visible per item. Unsupported material categories block a definitive overall assessment. P0 `payment_status=not_tracked`, `confirmed_due_amount=null`; no fake paid/remaining controls.

P0 retains no confirmed obligations. Live corrections do not assert that earlier obligations have been canceled; display that historical estimates may change and payment/obligation history is not tracked. If immutable assessments are enabled later, correction creates a revision/review and retains prior inputs/allocations with current-access checks; it cannot overwrite originals.

## Performance and scope

Batch per date set and currency pair, preload source associations and sync maps, avoid per-account-per-day queries, enforce bounded date input and validate all sort/filter parameters. Measure SQL in new integration tests using existing query-capture helper. No nightly job, global layout finance query, new frontend controller, monthly chart or report reuse in P0. Any additional file or outbound behavior requires revised approval.
