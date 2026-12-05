# Shared typed data contract — version 1 proposal

Owner/editor: Partner 3; Partners 1/2 review before freeze. **Not approved; not an existing Sure API.** Contract applies to native Ruby value objects, not a new public JSON endpoint. Additive fields require all consumers' review and contract version change if semantics change. No separate schema library or testing framework.

## Types and invariants

- `Decimal`: finite `BigDecimal`; transport/examples use base-10 strings. Reject Float, NaN/Infinity, blank numeric coercion, negative asset amounts where unsupported, shares outside 0..1 and invalid rates. Signed source debt/overdraft facts remain evidence; negative supported asset balance is review rather than silently clamped into zero.
- `Date`: validated Ruby Date / ISO `YYYY-MM-DD`; `Instant`: UTC ISO timestamp; `Currency`: supported `Money::Currency` ISO code. Monetary precision follows source values; no intermediate rounding, display rounding from approved policy/currency precision once.
- `Unknown<T>` is `T | nil`, always accompanied by a reason. Known zero is explicit decimal zero. Collections are present, possibly empty; absence of assets/debts must be confirmed to mean no relevant external facts.
- `SourceKey`: internal opaque identity, authorized account UUID plus component; no names in key. Never trust client-provided source/component/obligation IDs. `component_key` is stable (`cash`, `asset_value`, future `holding:<security_uuid>`), not a balance row UUID that can change after sync.
- One item per `(source_key, component_key, as_of)`; one deduction per canonical underlying obligation/date. Engine rejects duplicates, does not silently sum them. Same currency requires no stored FX quote.
- Adapter consumes full unscaled source component; it never applies beneficial share/exclusions. Engine applies them once. Confirmed exclusions are **amounts attributable to the user's share**, in original currency, not percentages of account total.

## AssessmentInput

| Field | Exact type / constraints / owner |
| --- | --- |
| `contract_version` | Integer `1`; Contract |
| `requested_date`, `assessment_date` | Date; reader resolves effective anniversary date as in architecture, both <= local observed date for actual estimates |
| `observed_at`, `timezone` | Instant, valid family-resolved zone string; boundary injects, engine never reads clock |
| `currency` | Currency; requested reporting currency resolved from exact-date input, never retroactively from current preference |
| `policy_id`, `rule_version` | String or nil when missing; approved immutable policy identifier/version, validated by Policy, never user-supplied “approved” boolean |
| `policy` | Frozen policy pack or nil: `madhhab=hanafi`, approval reference, monetary grouping, debt allocation/eligibility, essential-needs policy, Nisab basis/weight(s), calendar mode, rate, rounding mode, freshness tolerances; each field must be approved before support |
| `eligibility` | Capacity `confirmed_eligible / confirmed_not_eligible / unknown`; `hawl_start`, `lunar_anniversary`: Date?; continuity `confirmed_no_depletion / confirmed_depletion / unknown`; confirmation actor/time/source; contradictions[]; no age inferred from Sure user |
| `threshold_facts[]` | Per start/end date: `as_of`, basis, metal quote(s) with Decimal price per gram, Currency, Date, provenance; approved gram weights from policy; normalized quote price Decimal? and FX evidence. No precomputed magic threshold supplied by UI |
| `items[]` | Item shape below; reader collects **all authorized candidate types**, not only those with known support |
| `liabilities[]` | Liability shape below; `liability_inventory_confirmed`: Boolean? separately records user completeness confirmation |
| `history` | `{start_snapshot: Endpoint?, end_snapshot: Endpoint?, coverage: Coverage, confirmations: Evidence[], contradictions: Reason[]}`. Endpoint includes date, items/liabilities under same typed shapes and dated threshold facts. No recursive history, no duplicate active group input |
| `sync_state` | `{state: ready/updating/failed/stale/unknown, authorized_accounts: SyncEvidence[], read_fingerprint: String, coherent: Boolean}`; account-only sanitized evidence; no raw error message |
| `warnings[]` | Warning shape below, filtered by current access |
| `input_revision` | Nonnegative Integer from profile; reader captures for consistency, not an eligibility rule |

`Coverage = {state: verified / user_confirmed / incomplete / contradicted, from: Date?, to: Date?, missing_facts: Reason[], provenance: Evidence[]}`. User-confirmed continuity does not equal fully verified daily history. Essential unresolved historical facts still produce review. Automatic depletion/Hawl discovery is P1; endpoints alone cannot prove absence of depletion.

`Endpoint = {date: Date, items: Item[], liabilities: Liability[], liability_inventory_confirmed: Boolean?, threshold_as_of: Date, capacity: CapacityStatus, evidence: Evidence[]}`. `threshold_as_of` references exactly one matching `threshold_facts[].as_of`, never a future quote. Main `items`/`liabilities` are the assessment-date snapshot; `history.end_snapshot=null` denotes reuse of that snapshot, not absence of end data. `start_snapshot=null` is missing start evidence and requires review unless an explicitly approved confirmation method supplies all needed start facts. Never copy today's items as start.

`ThresholdFact = {as_of: Date, basis: gold/silver/lower_of_both, quotes: MetalQuote[], issues: Reason[]}`; `MetalQuote = {metal: gold/silver, price_per_gram: Decimal?, currency: Currency, quoted_on: Date?, normalized_price_per_gram: Decimal?, fx: FxEvidence, evidence: Evidence[], data_state: DataState}`. Weight is taken from the approved policy pack, not an unvalidated input override. `FxEvidence` is the `fx` shape in Item below.

`SyncEvidence = {authorized_source_key: SourceKey, latest_sync_id: UUID?, latest_state: pending/syncing/completed/failed/stale/unknown, latest_started_at: Instant?, latest_completed_at: Instant?, last_successful_sync_id: UUID?, last_successful_completed_at: Instant?}`. Reader emits only source keys it can still authorize, never provider error text or hidden sibling syncs. Read fingerprint combines authorized IDs, input revision and relevant sync/source timestamps; it is a consistency signal, not proof of financial completeness.

### Item

| Field | Type / semantics |
| --- | --- |
| `source_key`, `component_key`, `source_type` | Internal String, String, verified accountable/component type |
| `as_of`, `source_observed_on`, `source_updated_at` | Date, Date?, Instant?; materialization date and provider observation date are distinct |
| `source_amount`, `original_currency` | Decimal?, Currency; absolute component, not movement totals |
| `normalized_amount` | Decimal? in reporting currency, **before ownership/exclusions** |
| `ownership_share` | Decimal? 0..1 with explicit beneficial confirmation; app owner/share is evidence only |
| `confirmed_owned_exclusions` | `{entrusted: Decimal?, prohibited_remaining: Decimal?, other_approved: Decimal?}` original currency amounts attributable to owned share; unknown is not zero; no overlapping exclusion categories |
| `normalized_owned_exclusions` | Same keys, independently converted using this item's validated rate; reader performs currency transformation only |
| `classification` | `monetary_cash / personal_asset / rental_asset / operating_asset / precious_metal / trade_asset / trading_share / long_term_share / receivable / crypto / fund / pension / bond / sukuk / agriculture / livestock / unknown`; engine decides inclusion according to approved support |
| `purpose`, `ownership_state` | Confirmed dated purpose or `unknown`; `confirmed / third_party / joint_confirmed / unknown` |
| `fx` | `{kind: identity/stored, rate: Decimal?, quoted_on: Date?, requested_on: Date, from:, to:, row_id: UUID?, source: String?, validation: valid/missing/stale/future/invalid/unverified}` |
| `evidence[]` | Structured Evidence: source table/key, effective date, observation time, provenance kind `ledger / stored_rate / user_confirmation / approved_policy`, redacted/source-safe reference. Stored rate source is `exchange_rates:<id>` unless vendor independently known |
| `data_state`, `issues[]` | DataState plus reasons; quality gaps cannot be overridden by ownership confirmation |

### Liability

`source_key`, `obligation_key` (canonical authorized source account/underlying debt identity), `as_of`, `currency`, `ownership_share`, `remaining_principal` (Decimal? total), `remaining_attributable_principal` (Decimal? evidence for user share), `confirmed_eligible_amount` (Decimal? **already attributable**, not scaled again), `normalized_eligible_amount` (Decimal? currency conversion only), `policy_id`, `payment_links[]` (authorized supporting identities only), `fx`, `evidence[]`, `data_state`, `issues[]`.

Validate remaining-attributable principal <= total × confirmed share; eligible amount <= remaining attributable principal; interest/settled/unestablished future amounts cannot qualify. Engine validates eligibility policy and deduplicates by obligation key; it never reapplies share to the already attributable eligible deduction. Bills and matched payments corroborate remaining debt, not separate deductions. P0 one obligation per linked liability account; unsupported multiple/ambiguous obligations go to review.

## AssessmentResult

| Field | Type / invariant |
| --- | --- |
| `contract_version`, dates, currency, policy/version | Echo validated identifiers, requested/effective date, observed time and input revision |
| `completeness` | `complete / partial / blocked`; critical uncertainty prevents definitive amount/status |
| `eligibility_status` | `eligible / below_nisab / hawl_in_progress / not_eligible / needs_review`; incomplete always `needs_review` |
| `result_kind` | `live_estimate` in P0; P1 confirmed obligations require a separate approved contract |
| `payment_status` | `not_tracked` in P0; never infer paid/unpaid from charity/goal/reservation |
| `gross_eligible`, `eligible_deductions`, `net_zakatable`, `nisab`, `rate` | Decimal? reporting currency except dimensionless rate. Overall values null when unknown; `net=max(0,gross-deductions)` only on validated complete monetary group |
| `supported_subtotal` | Decimal? known supported eligible gross, clearly not the overall base |
| `estimated_amount` | Decimal? complete approved estimate/projection only; zero only for complete known ineligibility/below threshold. No definitive zero through uncertainty |
| `supported_subset_estimate` | Decimal? optional explicitly conditional subset projection if subset's policy/debt/Hawl facts permit; does not imply overall liability. May be null while subtotal is known |
| `confirmed_due_amount` | Always null P0; `eligible` at anniversary remains an estimate, not recorded debt/payment history |
| `anniversary`, `coverage`, `groups[]` | Date?, explicit coverage facts, typed monetary group with dated threshold/start/end eligibility and policy reference; no unsupported in-kind group calculations |
| `breakdown[]` | Item identity, date/currency, source amount, included amount Decimal?, treatment `included/excluded/review`, classification, rule IDs, reason codes, data state, provenance. Confirmed excluded row contribution is zero; unknown row contribution null |
| `warnings[]` | `{code: Reason, severity: info/warning/blocking, authorized_source_key: String?, explanation_key: String}`; no raw exception or other-user identity |

`MonetaryGroup = {group_id: String, policy_id: String, rule_version: String, currency: Currency, start_date: Date?, end_date: Date, gross_eligible: Decimal?, eligible_deductions: Decimal?, net_zakatable: Decimal?, start_nisab: Decimal?, end_nisab: Decimal?, rate: Decimal?, estimated_amount: Decimal?, completeness: Completeness, eligibility_status: EligibilityStatus, reason_codes: Reason[]}`. P0 has at most the approved monetary group, never agriculture/livestock in-kind units hidden inside money fields. `groups[]` cannot produce an overall complete result when material candidates remain in review.

### Transformations (exclusive responsibility)

Reader/SourceQuality: access, dates, native components, sync/history evidence, canonical IDs and source-quality checks. FxReader: stored quote selection/validation, `Money#exchange_to(... custom_rate:)` normalization for source and exclusion values; no rounding. Engine: owned gross = normalized component × share; lawful gross = owned gross − normalized confirmed exclusions; validate bounds, then classify/group/deduct/threshold/Hawl/rate exactly once. Presenter: localized formatting and approved display rounding, no arithmetic changing base. InputWriter: metadata validation/persistence, never source balance storage. UI never posts derived totals or an approved-policy flag.

### Vocabulary

`DataState`: `usable`, `missing`, `stale`, `unsupported`, `needs_review`.

Reasons (stable proposed codes, Rules owner maintains): `cash_included`, `personal_use_excluded`, `rental_asset_excluded`, `operating_asset_excluded`, `third_party_excluded`, `owned_exclusion_applied`, `ownership_unknown`, `purpose_unknown`, `policy_unapproved`, `capacity_unknown`, `capacity_not_eligible`, `hawl_unknown`, `hawl_in_progress`, `continuity_contradicted`, `complete_depletion`, `nisab_not_met`, `threshold_missing`, `debt_policy_unapproved`, `debt_unverified`, `debt_already_settled`, `duplicate_component`, `duplicate_obligation`, `invalid_input`, `missing_balance`, `historical_coverage_missing`, `fx_missing`, `fx_future`, `fx_stale`, `fx_invalid`, `source_quality_unverified`, `upstream_fx_gap`, `holding_observation_stale`, `anchor_date_mismatch`, `sync_pending`, `sync_failed`, `sync_stale`, `source_changed`, `category_unsupported`, `payment_not_tracked`.

Rejected/unauthorized IDs return the same scoped not-found response; do not emit their identity in warnings. Add reasons only through contract review and localized presentation mapping. Critical unknowns dominate status; an exclusion or subtotal cannot mask a material review row.

## Synthetic contract fixture (not production output or approval)

All numbers hypothetical. Assume a future team-approved test policy `synthetic-cash-v1`: 0.025 monetary rate, confirmed lunar dates represented as Gregorian dates, gold basis 85g, exact positive manual quote at both endpoints, all other conditions confirmed. This policy ID is a **test fixture only** and cannot authorize runtime use.

```json
{
  "contract_version": 1,
  "requested_date": "2026-12-05",
  "assessment_date": "2026-12-05",
  "observed_at": "2026-12-05T07:00:00Z",
  "timezone": "Asia/Hebron",
  "currency": "USD",
  "policy_id": "synthetic-cash-v1",
  "rule_version": "1",
  "input_revision": 3,
  "eligibility": {
    "capacity": "confirmed_eligible",
    "hawl_start": "2025-12-16",
    "lunar_anniversary": "2026-12-05",
    "continuity": "confirmed_no_depletion"
  },
  "threshold_facts": [
    {"as_of": "2025-12-16", "basis": "gold", "quotes": [{"metal": "gold", "price_per_gram": "100", "normalized_price_per_gram": "100", "currency": "USD", "quoted_on": "2025-12-16", "data_state": "usable", "evidence": [{"kind": "user_confirmation", "reference": "synthetic manual quote"}]}], "issues": []},
    {"as_of": "2026-12-05", "basis": "gold", "quotes": [{"metal": "gold", "price_per_gram": "100", "normalized_price_per_gram": "100", "currency": "USD", "quoted_on": "2026-12-05", "data_state": "usable", "evidence": [{"kind": "user_confirmation", "reference": "synthetic manual quote"}]}], "issues": []}
  ],
  "items": [{
    "source_key": "synthetic-account-a", "component_key": "cash", "source_type": "Depository",
    "as_of": "2026-12-05", "source_amount": "12000.0000", "original_currency": "USD",
    "normalized_amount": "12000.0000", "ownership_share": "1",
    "confirmed_owned_exclusions": {"entrusted": "0", "prohibited_remaining": "0", "other_approved": "0"},
    "normalized_owned_exclusions": {"entrusted": "0", "prohibited_remaining": "0", "other_approved": "0"},
    "classification": "monetary_cash", "purpose": "owned_savings", "ownership_state": "confirmed",
    "fx": {"kind": "identity", "rate": "1", "quoted_on": "2026-12-05", "requested_on": "2026-12-05", "from": "USD", "to": "USD", "row_id": null, "source": "same_currency", "validation": "valid"},
    "data_state": "usable", "issues": [], "evidence": [{"kind": "ledger", "reference": "synthetic dated closing balance"}]
  }],
  "liabilities": [],
  "liability_inventory_confirmed": true,
  "history": {"start_snapshot": {"date": "2025-12-16", "items": [{"source_key": "synthetic-account-a", "component_key": "cash", "as_of": "2025-12-16", "source_amount": "10000", "normalized_amount": "10000", "ownership_share": "1", "classification": "monetary_cash", "data_state": "usable"}], "liabilities": [], "liability_inventory_confirmed": true, "threshold_as_of": "2025-12-16", "capacity": "confirmed_eligible", "evidence": []}, "end_snapshot": null, "coverage": {"state": "user_confirmed", "from": "2025-12-16", "to": "2026-12-05", "missing_facts": [], "provenance": []}, "confirmations": [], "contradictions": []},
  "sync_state": {"state": "ready", "coherent": true},
  "warnings": []
}
```

This compact example is an illustrative projection, not a complete validated input. It abbreviates Evidence, SyncEvidence, policy pack, quote FX and start endpoint item fields; the executable contract fixture must expand every field from the tables, using start dated component10,000 with identical confirmed share/exclusions and identity FX dated to that start, and no debts. Null `end_snapshot` means the main input's items/liabilities are the effective end-date snapshot; it does not mean end wealth is unknown. Engine derives net totals from those items; adapter/UI may not supply authoritative net totals. Confirmation provenance in the expanded fixture must explicitly record the actor/time for both endpoints and user-confirmed continuity; no missing required field is automatically defaulted.

Expected result: complete / eligible / live_estimate / not_tracked; gross 12,000, deductions 0, net 12,000, Nisab 8,500, rate 0.025, estimate 300, confirmed due null, included cash breakdown under R01/R02/R05. Threshold is not subtracted. With 2,000 confirmed attributable remaining prohibited funds, net 10,000 → estimate 250. With an unknown material holding, overall completeness partial, eligibility needs_review, overall net/estimate null; known cash subtotal remains 12,000.
