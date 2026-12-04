# R08 — Database design

Status: proposed PostgreSQL schema for R10/R11 approval; no migrations or schema changes in R08. All names and types below are design decisions, not claims that tables already exist.

## 1. Reuse Sure rather than duplicate facts

The inspected [fork schema](https://github.com/danasamaro/sure/blob/feat/zakat/db/schema.rb) uses UUIDs for accounts and balances. Accounts contain family and owner references, currency and monetary balances; dated balances contain account, date and currency. Account ownership for app access and account shares are not verified economic ownership. Sure has directed dated FX records and a separate currency-pair catalog. Reuse `users`, `families`, `accounts`, `account_shares`, `entries`, `balances`, `exchange_rates` and `exchange_rate_pairs` through authorized adapters. Do not create a second transaction ledger, family table or live FX table. Preserve the rate actually used in assessment evidence because upstream records may be corrected. Check exact local foreign keys, monetary semantics, indexes and deletion callbacks before writing migrations.

## 2. Conventions

All new PKs UUID, server generated; Rails timestamps non-null UTC. Dates are civil dates (assessment timezone and Hijri convention captured in policy snapshot). Effective intervals are half-open `[effective_from, effective_to)`; null end = open-ended; end must exceed start. Decimal calculations use BigDecimal. Store source financial amounts without loss: PostgreSQL unconstrained `numeric` for exact source rates, money/evidence and intermediate totals, with finite-value checks and application input bounds (max 24 integer digits and 30 fractional digits for user inputs; no silent truncation, reject out-of-range inputs). Fractions use exact numeric with 0..1 constraint and at most 12 decimal places for input; reject excess precision. Round only final display/payment amounts according to R03/R10 policy; retain unrounded result and rounding metadata. Currency is validated against Sure's supported currency registry plus uppercase three-letter DB check. Country optional uppercase two-letter code, independent of madhhab. No Float; JSON decimal values serialized as strings, not JSON float numbers. `numeric` checks must explicitly exclude NaN and infinities.

`NN` = NOT NULL; `UQ` = unique; `FK` = foreign key. All fields NN unless marked optional. Common created_at/updated_at omitted below. No hardcoded default school, currency, share or nisab value. Unknown values are nullable with a reason, never default zero.

## 3. Proposed tables

| Table | Fields (in addition to id/timestamps) | Keys and checks |
| --- | --- | --- |
| `zakat_profiles` | family_id UUID, user_id UUID, madhhab string optional, base_currency string optional, country string optional, preferred_policy_key string optional, input_generation bigint default 0, lock_version integer default 0 | FK family/user; UQ family+user and family+id; FK family+user to users; school allowlist if set; generation nonnegative. One profile per person within family. |
| `zakat_asset_profiles` | family_id UUID, profile_id UUID, account_id UUID, effective_from date, effective_to date optional, kind string, subtype string optional, purpose string optional, details jsonb default {}, evidence_status string, evidence_source string optional | Tenant-qualified FKs; UQ family+profile+account+effective_from; no overlapping effective rows for same profile/account; validated kind and typed details (no arbitrary sensitive free text). |
| `zakat_ownerships` | family_id UUID, account_id UUID, profile_id UUID, effective_from date, effective_to date optional, fraction numeric optional, attributed_amount numeric optional, amount_currency string optional, evidence_status string, evidence_source string optional, confirmed_at timestamptz optional, lock_version integer default 0 | Tenant-qualified FKs; UQ family+account+profile+effective_from; no overlapping active dated ownership records; confirmed fraction 0..1 OR dated amount evidence; transactional cross-row sum check below. |
| `zakat_rule_versions` | madhhab string, version string, artifact_digest string, source_refs jsonb, effective_from date, effective_to date optional, reviewed_at timestamptz optional, status string | UQ school+version; allowlisted school/status; approved records require review metadata; immutable approved payload. No separate `zakat_madhhabs` table: four codes are a registry. |
| `zakat_nisab_policies` | rule_version_id UUID, policy_key string, version string, basis string, country string optional, source_key string, effective_from date, effective_to date optional, fine_weight_grams numeric optional, fixing string optional, date_policy string, reviewed_at timestamptz optional, status string | FK rule version; UQ rule_version+key+version; basis gold/silver/authority_published; market weight positive and fixing required; reviewed effective policy required for calculation. |
| `zakat_nisabs` | policy_id UUID, effective_from date, effective_to date optional, observed_on date optional, published_at timestamptz optional, verified_at timestamptz optional, currency string, amount numeric, unit string, source_ref string, source_version string, revision integer, supersedes_id UUID optional, status string | FK policy/self; amount positive finite, revision >= 1; UQ policy+effective_from+revision; verified records require verified_at; unit distinguishes metal quote from published threshold; corrections append a row, not mutate facts. |
| `zakat_assessments` | family_id UUID, profile_id UUID, assessment_date date, revision integer, input_generation bigint, input_digest string, rule_version_id UUID optional, nisab_id UUID optional, base_currency string optional, status string, nisab_amount numeric optional, zakatable_total numeric optional, due_unrounded numeric optional, due_amount numeric optional, evidence jsonb, reason_codes jsonb, supersedes_id UUID optional | Tenant-qualified profile/self FK; FK rule/nisab; UQ profile+date+revision, profile+date+input_generation+input_digest; revision positive; due only when complete; complete requires version, currency, threshold, totals, due and evidence. |
| `zakat_assessment_items` | family_id UUID, assessment_id UUID, asset_key string, account_id UUID optional, valuation_date date, classification string, reason_code string, source_balance numeric optional, source_currency string optional, fx_rate numeric optional, fx_date date optional, fx_source string optional, ownership_fraction numeric optional, attributed_amount numeric optional, evidence jsonb | Tenant-qualified assessment/account FK; UQ assessment+asset_key; allowed group included/excluded/unresolved; included requires attributed amount; unresolved amount unknown; FX positive if present. Do not persist another person's private share. |
| `zakat_audit_events` | family_id UUID, profile_id UUID optional, actor_user_id UUID optional, event_type string, occurred_at timestamptz, request_id string optional, metadata jsonb default {} | Tenant-qualified references; allowlisted event types; append-only operational audit metadata, no raw bank payload, account names or secrets. |

Optional `zakat_payments` deferred (not required for R08 MVP); no money movement. A durable recalculation/outbox table is deferred to R16–R17 design if an existing reliable mechanism cannot be reused.

### Ownership-specific integrity

- Confirmed records require source and confirmation time; draft/disputed/unknown records cannot yield confirmed ownership. Known zero is valid. Amount-based evidence must include currency and date (store as single-day interval); never mix amount and fraction in one record. Fraction is the MVP confirmed joint-ownership method. Amount-only evidence remains unresolved if cross-participant consistency cannot be established. An amount-based confirmation may be supported only after R10 defines an auditable same-date balance and reconciled total for all claims; never compare incompatible currencies.
- Add exclusion constraints using `daterange` overlap with equality on account/profile (and family) for ownership and asset-profile effective intervals, with `btree_gist` only after deployment permission is verified. Alternative: serialized writes and database trigger protecting intervals; do not rely solely on a Rails uniqueness validation. Corrections split/replace effective intervals in a transaction and audit prior evidence; historical assessment evidence remains immutable.
- Cross-row fraction sum cannot be guaranteed with a simple CHECK. Lock the existing account row for every ownership mutation, check every affected interval boundary and sum confirmed fractions for all participants, reject sums >1. Enforce in a database trigger or a restricted single write service plus DB permissions; use consistent account lock ordering and concurrency tests. A remainder is unassigned, never inferred. Do not expose other participants' evidence to the editing user.
- Ownership confirmation policy: user may submit their own claim; confirmation requires agreed evidence and account-level write authorization (read-only share cannot confirm). Joint-account changes may require a designated verifier; without an approved confirmation workflow keep them unresolved. This is a proposed conservative policy, pending R10/team approval.

## 4. ERD

```mermaid
erDiagram
  FAMILIES ||--o{ USERS : contains
  FAMILIES ||--o{ ACCOUNTS : contains
  USERS ||--o{ ACCOUNT_SHARES : receives
  ACCOUNTS ||--o{ ACCOUNT_SHARES : grants
  ACCOUNTS ||--o{ BALANCES : records
  ACCOUNTS ||--o{ ENTRIES : records
  USERS ||--o| ZAKAT_PROFILES : selects
  FAMILIES ||--o{ ZAKAT_PROFILES : scopes
  ZAKAT_PROFILES ||--o{ ZAKAT_ASSET_PROFILES : classifies
  ACCOUNTS ||--o{ ZAKAT_ASSET_PROFILES : describes
  ZAKAT_PROFILES ||--o{ ZAKAT_OWNERSHIPS : claims
  ACCOUNTS ||--o{ ZAKAT_OWNERSHIPS : allocates
  ZAKAT_RULE_VERSIONS ||--o{ ZAKAT_NISAB_POLICIES : governs
  ZAKAT_NISAB_POLICIES ||--o{ ZAKAT_NISABS : resolves
  ZAKAT_PROFILES ||--o{ ZAKAT_ASSESSMENTS : receives
  ZAKAT_RULE_VERSIONS o|--o{ ZAKAT_ASSESSMENTS : applies
  ZAKAT_NISABS o|--o{ ZAKAT_ASSESSMENTS : supports
  ZAKAT_ASSESSMENTS ||--o{ ZAKAT_ASSESSMENT_ITEMS : details
  ACCOUNTS o|--o{ ZAKAT_ASSESSMENT_ITEMS : refers
  ZAKAT_PROFILES o|--o{ ZAKAT_AUDIT_EVENTS : records
```

Sure's FX records are read by the converter; their historical evidence is copied into items and threshold evidence rather than required as a live FK.

## 5. Tenant keys, checks and indexes

Create unique `(family_id,id)` keys on user/account parent tables only if absent and needed for composite FKs; existing nonunique indexes are not sufficient. Confirm local Rails/PostgreSQL support for composite foreign keys and schema dump format. Composite FK from `(family_id,user_id)` to users, `(family_id,account_id)` to accounts, `(family_id,profile_id)` to profiles, `(family_id,assessment_id)` to assessments; self/supersedes references must remain same subject/date or same policy as appropriate. Add UQ `(family_id,id)` on referenced zakat tables. Nullable account/actor references require an intentional deletion strategy, not a bypass on live writes. All tenant IDs required. Application-level scope is still required even with FKs. No client assignment of tenant, status, generation or calculated totals.

Indexes: ownership `(family_id,account_id,effective_from)` and `(profile_id,effective_from)`; asset profile `(profile_id,account_id,effective_from)`; policy `(policy_key,effective_from)`; nisab `(policy_id,effective_from,revision)`; assessment `(family_id,profile_id,assessment_date,revision)` and `(profile_id,input_generation)`; item `(family_id,assessment_id)`, `(account_id,valuation_date)`; audit `(family_id,occurred_at)` and `(profile_id,occurred_at)`. Avoid duplicate indexes covered by UQ constraints. Check positive finite thresholds/rates, enum domains, interval order, JSON object/array shapes, complete-result nonnull conditions, and coherent optional fields. Validate cross-table version/policy/date consistency at write time. Complete results cannot carry blocking reasons. Exclusions must have verified reasons.

## 6. Versioning and evidence

Assessment evidence records preferences, calendar convention, rule/source revision, cutoff, relevant authorized source identifiers/revisions, FX direction/date/rate/source, ownership, classification, rounding and completeness. Store only the subject's necessary financial facts. Do not duplicate full transaction histories: store the relevant dated derived facts and version/digest required for replay (R13/R14 define minimum evidence). Rule/source corrections produce new versions, not destructive edits. Same input generation/digest is idempotent; increment revision under profile lock. A result is stale if its generation no longer matches current generation, with historical status remaining immutable; never present stale data as current. Read authorization is rechecked on old assessments too.

## 7. Lifecycle and privacy

Global approved policy and public reference observations may be retained for reproducibility; they contain no personal data. Personal profiles, ownership, classifications, assessment items and audit records must follow Sure's user/family deletion and export workflow. Proposed MVP: on account deletion or access revocation immediately deny affected results; on account deletion purge account-linked personal assessment evidence (including dependent aggregates), ownership and asset profiles, and invalidate the affected subject. On user/family deletion purge personal zakat records including derived data and cache/job artifacts; no indefinite financial snapshot retention. Use controlled deletion service and transactional FK ordering; choose RESTRICT on account/profile/assessment evidence until cleanup service exists, CASCADE for strictly dependent rows only once verified. Account deletion must not fail silently or orphan JSON evidence. Audit metadata without identifiers may be kept only if approved; initial retention proposal 90 days for operational audit and no longer than account lifecycle for personal results, subject to team/privacy review. Backups expire under the deployment retention policy and are access-controlled.

## 8. Migration and acceptance plan (R11)

1. Review local schema, table naming and existing destructive callbacks; confirm FK compatibility and migration version. Use additive migrations first; no edits to `schema.rb` by hand.
2. Add reference tables, profile, ownership/asset, assessment/items, then audit; add checked constraints and indexes. Add parent unique indexes safely (concurrent where appropriate, outside transaction) and validate FKs; do not silently backfill ownership.
3. Test fresh migrate, existing dev DB upgrade, rollback/reapply and schema reload on disposable test DB. Never reset a teammate's database. Review migration reversibility; rollback of new tables can delete zakat data, so use backup/forward repair in deployed environments.
4. Test FK/tenant mismatches, duplicate rows, overlap/range and concurrent sum >1, zero vs unknown, NaN/infinity, currency mismatches, date boundary and correction replay, stale generations, deletion/export and no changes to original financial data.

Open decisions: exact R10 statuses/field names, approved ownership confirmation workflow and retention, date policy and amount-based ownership, migration compatibility/extension privileges. R08 proposes dedicated `zakat_profiles` rather than User preferences JSON to allow constraints, locking and independent lifecycle; do not maintain two sources of truth.
