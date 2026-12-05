# 14 — Acceptance, requirements and delivery traceability

All runtime status below is **planned/unimplemented**. Hanafi-only school selection is confirmed; complete policy/scope approval and baseline are pending. Supported = proposed P0 behavior after gates; review = visible unresolved input/category, not authoritative zero; deferred = no numeric support until additional explicit scope/policy/files/tests. See [12](12_IMPLEMENTATION_PLAN.md) for tasks and [13](13_TEST_REGRESSION_PLAN.md) for test files, regression sets and commands.

## Functional requirements

| ID | Proposed disposition / task | New acceptance tests / evidence | Source / gate |
| --- | --- | --- | --- |
| FR-01 | P0 setup + dedicated authenticated page; T4 | Four Zakat controller files; new system test: preview/auth/nav/setup/date/currency/validation | Unified §3/AC-01; A-08/G0 |
| FR-02 | P0 automatic authorized dated sources; T3/T5 | Reader/cash-slice/auth tests: exact components/currency/sync, no replacement manual balances | Source Current/Account/Balance in04; AC-05 |
| FR-03 | P0 ownership/purpose/lawful-part review; T1/T2/T4 | Writer/engine/controller/auth: share bounds, unknowns, private/revoked IDs and source untouched | Research §§1/4; AC-01; A-01/03 |
| FR-04 | P0 approved monetary group/Nisab/Hawl/income/debt; T2/T6/T7 | Policy/engine literals12,000→300, exact threshold, lawful exclusion, continuity, debt and grouping | Research §§1/2/5/6; AC-02/03/04; A-02/04 |
| FR-05 | P0 personal/rental/operating classification; T7 | Engine/reader: home/car excluded, retained rent counted once, unknown resale review | Research §4/8; AC-04; A-03 |
| FR-06 | P0 dated FX/source quality; T3 | FxReader/SourceQuality: missing/stale/future/invalid positive rate and pre-contaminated source balance cases | Source Money/ExchangeRate/SyncCache; AC-05; A-05 |
| FR-07 | P0 explainable result/partial/null/reason states; T2/T4 | Presenter/controller/system: dates/rules/source amounts/threshold, no false due/zero/paid | Contract v1; AC-01/02; A-02/06 |
| FR-08 | **Mandatory P0** actual historical recalculation; T8 | Real native endpoint/job/import/materialized-history tests + system sync refresh; amount/date edit/delete/import independently | Entry/Import/Sync paths; AC-06; R12 |
| FR-09 | P0 isolation/tests/docs; T0/T9/T10 | Authorization/lifecycle/preservation, full regression+CI and documentation audit | AC-07/08; all NFR; baseline blocked |
| FR-10 | P1 conditional metals/trading shares/resale goods; O1 | Not yet supported. First RGR for approved rule boundaries, dated values, grouping and dedup, then actual integration | Research §§3/4/7/8; AC-09; A-02/03/05 |
| FR-11 | P1 conditional chart and automatic Hawl as separate enhancements; O2 | Not yet supported. Coverage/contradiction/month-end gaps and no monthly-sum tests required | R02/R12; AC-09; A-02/05 |
| FR-12 | P1 conditional immutable assessments/revisions/payment allocations; O3 | P0 `not_tracked`, confirmed_due null. Future tests intention/duplicates/preserved versions/edit-delete/revoked total privacy | R11; AC-09; A-06/10 |
| FR-13 | P1 conditional off-platform assets; O4 | Not yet supported. Unique external-vs-linked identities, ownership/date/duplicate tests before enabled | AC-09; A-07 |
| FR-14 | P2 deferred complex investments/debts/crops/livestock; O5 | P0 engine/UI review paths for each category; no automatic rates/schedules claimed. Future distinct policy/unit/boundary matrices | Research §§6–10; R06–R10; AC-09 |

## Nonfunctional requirements

| ID | Implementation task / test / audit | Evidence and status |
| --- | --- | --- |
| NFR-01 native stack | T1–T10; Minitest/DS/Hotwire shape; dependency/framework diff audit | Architecture/AGENTS/Gemfile pins verified; no new dependency/framework proposed |
| NFR-02 finance read-only | T3/T5/T8/T9 preservation assertions; no jobs/provider/AI on Zakat, native sync edits tested separately | Source writers unchanged; new base suppresses inherited AutoSync only on new routes, proposal awaits approval |
| NFR-03 additive schema and exact edits | T1/T9 migration/lifecycle tests and manifest review | Three-path allowlist; **SEC-01 fourth configuration edit is outside current scope** pending separate amendment. No silent exception |
| NFR-04 preserve tests / isolated baseline | T0/T10 full commands, audit hashes/name-status/seeds/counts, no legacy test edits | Current Node FAIL and full baseline BLOCKED; no known-failure approval |
| NFR-05 individual/family privacy | T1/T4/T9 forged IDs/shared/revoked/admin/impersonation/guest/lifecycle/log tests | Current access distinct from beneficial ownership; SEC-01 redaction gate open |
| NFR-06 deterministic precision/evidence/no AI | T1/T2/T3 contract/engine/FX tests: null vs0, finite decimals, exact date/rate, no network/clock | Typed contract proposed, no production output. No assistant/MCP/AI registration |
| NFR-07 planning-only/no Git writes | Final preservation audit, input fingerprints and current HEAD | Only new TO-BE Markdown; no application/test/migration/config implementation, no commit/push/merge |

## Executable rule mapping (all twelve)

| Rule | Evidence | Scope / task / tests |
| --- | --- | --- |
| R01 cash | Research §1 | Proposed P0 T2/T3/T5/T7; lawful owned cash/grouping/share/exclusions/investment component/dedup tests; unknown review |
| R02 Nisab/Hawl | Research §2 | Proposed P0 T2/T6; start/end quote/exact threshold/continuity/dip/depletion/confirmed dates tests. Auto-discovery O2 deferred |
| R03 metals | Research §3 | O1 deferred; P0 unsupported/review. Any future alloy/purity/jewelry/stones/grouping policy needs specialist signoff + RGR |
| R04 property/vehicles | Research §4 | P0 exclusion/review T7; future resale O1; tests retained rent once and intent unknown |
| R05 acquired wealth | Research §5 | P0 T6/T7; same-kind retained income active Hawl, transfers not income or reset; no double profit |
| R06 debts/receivables | Research §6 | P0 approved deductions T1/T7, principal/settled/interest/dedup tests; receivable classes/arrears O5 review |
| R07 investments | Research §7 / IIFA candidates in07 | Reliable P0 cash T3/T7; trading O1; long-term/funds/crypto/etc O5. Tests total vs components/date/quality, no universal ratio |
| R08 business/trade | Research §8 | P0 operating classification/review T7; simple trade O1, complex business O5. No unsupported cash+inventory+receivables aggregate |
| R09 agriculture | Research §9 | O5 deferred; P0 category_unsupported review T2/T4; no 2.5%/annual Hawl/automatic kg conversion |
| R10 livestock | Research §10 | O5 deferred; P0 review T2/T4. No herd value2.5%, cross-category Nisab, unapproved cattle/camel schedule |
| R11 eligibility/payments/revisions | Research additional rules | P0 capacity/state separation T2/T4/T9; not_tracked rather than paid0. O3 versioned obligations/payments deferred |
| R12 recalculation/monthly | Research §2/additional + unified mandatory FR-08 | P0 T8 actual historical update/sync; O2 monthly independent estimates deferred; no sum |

## Acceptance cases

| Case | Tasks / evidence required before accepted |
| --- | --- |
| AC-01 | T1/T2/T4/T9; only scoped Zakat writes, unknown ownership/purpose/policy/capacity/price visible; source unchanged |
| AC-02 | T2/T6; approved independent literal money/threshold/interest/rounding cases, each observed RED then GREEN |
| AC-03 | T6; endpoint prices, temporary dip, complete depletion vs unknown/debt-net-zero, new retained income, future due and prior-year date |
| AC-04 | T7; personal/rental/resale review, principal eligibility, no duplicate bill/loan/payment |
| AC-05 | T3/T5/T7; transfers/splits/goal/report flags/investment components, strict FX and upstream source quality |
| AC-06 | T8; each real add/edit/date move/delete/import scenario after native sync, historical rows and requests verified; no mocked final result |
| AC-07 | T1/T9; authorization/revocation/tampered nested IDs/log filtering/deletion/migration rollback and legacy workflow preservation |
| AC-08 | T0/T10; targeted and full actual commands/counts/seeds/artifacts/CI at integrated revision, approved baseline and exceptions; no weakened tests |
| AC-09 | Optional O1–O5 remain unaccepted; separate approvals/tests/files required before support claim. P0 review states tested |

## Final implementation docs / demo / submission checklist (not performed now)

- P2 `docs/zakat/rules.md`: exact supported rules, approved policy ID/version/date/approver, direct research source URLs/sections, worked examples and unsupported/review categories; distinguish source claims vs team choices.
- P3 `docs/zakat/architecture.md` + `verification.md`: actual source reads/data flow, date/FX/quality/ownership boundaries, schema and rollback notes, all tests/RGR/baseline/CI evidence and explicit unexecuted scopes/failures.
- P1 `docs/zakat/product.md` + `demo.md`: real setup/review/partial/sync flow, limitations, synthetic scenario, actual screenshots for UI review, accessibility/mobile, <=5 minute rehearsal. No fake production amounts, secrets or personal finance records.
- Demo timing proposal: 1 minute research/policy choices;2.5 minutes product/real data + historical correction;1.5 minutes architecture/tests/limitations. Demonstrate250→200 only after actual persisted historical change/sync, with approved hypothetical fixtures.
- Full latest integrated feature verification and preservation review before merge; CI green/required shard completion and branch protection evidence, current base, migrations exercised in disposable DB. No merge on unverified/failed checks.
- Future commit/push/PR/submission only when explicitly authorized. The supplied requirements state portal window **December5,2026,08:00–10:00 Asia/Hebron**, public fork branch and submission pinned to commit; verify portal/team instructions at delivery. Resubmit after authorized subsequent push. This plan did not browse/submit or assert current portal state.

## Review gate

Team approval required for candidate requirements/P0 policy and examples (especially A-02/A-04/A-05), individual ownership/history/privacy decisions, missing skill handling, shared base, contract, schema/lifecycle, three partner file manifest and SEC-01 scope amendment. Then complete executable baseline gate before implementation. No decision is implicitly approved by accepting document existence. **STOP here: no feature implementation, commit or push.**
