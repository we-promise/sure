# 08 — Additive database plan (approval required)

No migrations/schema changes were made during planning. Partner 3 exclusively owns proposed new `db/migrate/20261205020000_create_zakat_inputs.rb` (`CreateZakatInputs`, `ActiveRecord::Migration[8.1]`) and generated `db/schema.rb`. The reserved timestamp was not found among current migrations; recheck before approval. Follow verified UUID/decimal conventions from [schema:251](../../../db/schema.rb#L251), [823](../../../db/schema.rb#L823), and the latest [8.1 migration](../../../db/migrate/20261201120000_add_transactions_sync_start_date_to_mercury_accounts.rb).

## Common definitions

Four new P0 tables only. Every table: `id uuid PRIMARY KEY DEFAULT gen_random_uuid()`, `created_at` and `updated_at` Rails datetime NOT NULL. Foreign keys described below have explicit indexes. Unknown values are nullable, not default 0/true. String enums use check constraints and model validation; money checks reject NaN/Infinity as well as out-of-range values. No foreign keys from existing tables into Zakat, no legacy columns/indexes/constraints altered, no old model association/callback required.

Money confirmations: `decimal(19,4)` (matches source money precision); quote values: `decimal(24,12)`; share: `decimal(9,8)`. Reject nonrepresentable input before DB assignment, rather than silently round. Engine BigDecimal intermediates remain unrounded. Larger precision is not permission to invent source precision.

For each nullable numeric field the DB check is `column IS NULL OR (column::text NOT IN ('NaN','Infinity','-Infinity') AND <the stated bounds>)`; model parses/rejects nonfinite values before persistence. ISO fields use uppercase three-letter shape checks plus supported-currency model validation; bounded strings use Rails limit or matching length checks. All uniqueness constraints are actual database unique indexes, not just AR validation. Named ordinary FK indexes may be combined with the leading columns of the stated unique indexes; account lookup gets a separate account_id index for deletion and access filtering. No dynamic current-date DB check that would invalidate old rows as time advances.

## `zakat_profiles` → `Zakat::Profile`

| Column | Type / null / constraint |
| --- | --- |
| `user_id` | uuid NOT NULL, UNIQUE; FK users ON DELETE CASCADE |
| `reporting_currency` | string(3) NULL; ISO uppercase validation; preference only |
| `policy_id`, `rule_version` | string NULL; match approved policy pack when calculable; no default policy |
| `input_revision` | bigint NOT NULL DEFAULT 0; CHECK >=0; writer increments under profile lock |

Family is derived from the current effective user's family; do not duplicate a stale family ID on profile. Profile model belongs_to user; no `User#zakat_profile` edit. Reader scopes `Zakat::Profile.where(user: Current.user)` and never loads someone else's by submitted profile ID. Policy fields here are preferences only; historical contract uses exact-date DateInput.

## `zakat_date_inputs` → `Zakat::DateInput`

| Column | Type / null / constraint |
| --- | --- |
| `zakat_profile_id` | uuid NOT NULL; FK profile ON DELETE CASCADE |
| `as_of` | date NOT NULL; UNIQUE(profile, as_of) |
| `currency` | string(3) NOT NULL, uppercase supported currency |
| `policy_id`, `rule_version` | string NULL; dated policy selection, no unapproved “approved” column |
| `capacity_status` | string NOT NULL DEFAULT `unknown`; CHECK unknown/confirmed_eligible/confirmed_not_eligible |
| `hawl_start_on`, `lunar_anniversary_on` | date NULL; both present or both absent; anniversary > start when present; actual-period checks in model/engine |
| `continuity_status` | string NOT NULL DEFAULT `unknown`; CHECK unknown/confirmed_no_depletion/confirmed_depletion |
| `inventory_complete`, `no_other_qualifying_debts` | boolean NULL; explicit user fact, no default |
| `gold_price_per_gram`, `silver_price_per_gram` | decimal(24,12) NULL; finite >0 when present |
| `gold_quote_on`, `silver_quote_on` | date NULL; paired with respective price and source/currency; <= as_of; approved freshness validated outside DB |
| `gold_quote_currency`, `silver_quote_currency` | string(3) NULL; supported ISO when present |
| `gold_quote_source`, `silver_quote_source` | string NULL, max 255; source label/reference, escaped; no downloaded content |
| `confirmed_at` | datetime NULL; explicit user action timestamp, actor is profile user; unknown date input may be saved without confirmation |

All four fields price/date/currency/source are present together or absent per metal. Nisab basis, approved gram weights, rate, calendar/debt/grouping/rounding/freshness rules come from versioned approved Policy; not arbitrary editable JSON. A start/end needs its own date input and quote; never infer earlier metadata from today's row. Gregorian dates represent user-confirmed lunar dates only after A-02 approval.

## `zakat_asset_inputs` → `Zakat::AssetInput`

| Column | Type / null / constraint |
| --- | --- |
| `zakat_profile_id` | uuid NOT NULL; FK profile ON DELETE CASCADE |
| `account_id` | uuid NOT NULL; FK accounts ON DELETE CASCADE |
| `as_of` | date NOT NULL |
| `component_key` | string NOT NULL; P0 allowlist `cash` / `asset_value`; UNIQUE(profile, account, component_key, as_of) |
| `classification` | string NOT NULL DEFAULT `unknown`; CHECK complete classification enum in DATA_CONTRACT |
| `purpose` | string NOT NULL DEFAULT `unknown`; CHECK unknown/owned_savings/personal_use/rental/operating/trade/long_term_income; type-specific model validation |
| `ownership_status` | string NOT NULL DEFAULT `unknown`; CHECK unknown/confirmed/third_party/joint_confirmed |
| `ownership_share` | decimal(9,8) NULL; CHECK finite, 0<=share<=1; confirmation status/share consistency in model |
| `currency` | string(3) NOT NULL; exclusion denominations, must equal dated source component currency |
| `entrusted_amount`, `prohibited_remaining_amount`, `other_approved_exclusion_amount` | decimal(19,4) NULL; CHECK finite >=0; sum <= owned dated source amount enforced against fresh authorized evidence |
| `confirmed_at` | datetime NULL |

No source balance, account name or live total stored. Exact-date annotation only; no silent carrying monetary exclusions or purpose/ownership facts across time. No cascading update to legacy account when annotations change. Joint share support depends on approval; otherwise review even if enum reserved. P0 holding-specific annotations are not implemented; holding candidates remain review rows from adapter. Assets outside Sure require separate P1 model/manifest, not a fake account balance here.

## `zakat_debt_inputs` → `Zakat::DebtInput`

| Column | Type / null / constraint |
| --- | --- |
| `zakat_profile_id` | uuid NOT NULL; FK profile ON DELETE CASCADE |
| `account_id` | uuid NOT NULL; FK accounts ON DELETE CASCADE; model requires approved liability source type |
| `as_of` | date NOT NULL; UNIQUE(profile, account, as_of), one P0 underlying obligation/account/date |
| `currency` | string(3) NOT NULL; confirmed principal currency |
| `ownership_share` | decimal(9,8) NULL; finite 0..1 |
| `remaining_attributable_principal`, `eligible_principal` | decimal(19,4) NULL; finite >=0; CHECK eligible<=remaining when both present; model additionally checks attributable<=supported total×share |
| `policy_id`, `rule_version` | string NULL; exact approved treatment required for eligible deduction |
| `evidence_reference` | string NULL max255; nonsecret user reference, no raw provider/statement payload |
| `confirmed_at` | datetime NULL |

Canonical obligation key derived server-side from authorized liability account. No free-form client identity that can turn the same loan into multiple bill deductions. Missing reliable historical remaining principal still blocks; user confirmation of eligibility cannot repair missing financial evidence. No payment/occurrence/entry FK or automatic ledger creation in P0.

## Integrity, lifecycle and history limits

- Model/writer verifies profile.user matches effective current user and each account is currently accessible in that user's family on create/update/read. Composite cross-table tenancy cannot be enforced with the new ordinary FKs alone; tests must cover direct model validation and scoped writer paths. Do not add legacy composite keys just to solve this.
- Account/user/family deletion must not gain a new restrict failure. User→profile cascade; account→asset/debt annotations cascade; profile→all inputs cascade. Family's existing user/account deletion flows consequently remove private Zakat facts. Recheck existing lifecycle with new tests. No callback on User/Family/Account needed.
- Share revocation leaves no readable private amounts: reader and metadata endpoints intersect current access again. Retained annotations are inaccessible until authorized, never rendered as historical snapshots. They contain no copied source balance/name, but principal/exclusions are still private and must be access-controlled. Retention after revocation is an A-06 privacy choice; proposal is private inaccessible retention in P0, no background purge hook.
- Exact-date input corrections intentionally change live estimates with visible input_revision; no “confirmed obligation” table exists. If P1 obligations/payments are approved, require a separate schema/retention/versioning proposal, immutable revisions and access-safe redaction. Do not retrofit them silently into these tables.
- Transactional writer rejects stale revision, unauthorized nested account IDs, unsupported keys, future actual-date facts and derived-total parameters. All writes preserve source records unchanged. Guest mutations forbidden using existing restriction pattern.

## Migration / rollback gate

Run apply/rollback/reapply **only after implementation approval in a fresh disposable test DB**, retaining an authorized empty-base schema snapshot and legacy-row checks. Verify all four tables/indexes/checks/FKs, source table definitions/data unchanged, delete lifecycles and rollback removes only feature tables in child-before-parent order. Rollback is schema-safe for legacy tables but destroys feature-owned inputs; back up feature data and require operational approval on any populated deployment. Do not automatically migrate/reset/seed dev or production. No migration operation is executed in this planning phase.
