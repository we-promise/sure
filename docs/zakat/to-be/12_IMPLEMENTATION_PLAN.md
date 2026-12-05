# 12 — Dependency-ordered implementation plan

**Planning only. No implementation began.** Three human partners share one architecture, contract and baseline. No three independent planning forks. Use [09](09_FILE_OWNERSHIP.md) for exclusive exact paths and [13](13_TEST_REGRESSION_PLAN.md) for G-* existing-test sets. [DATA_CONTRACT](DATA_CONTRACT.md) is output 12's shared typed contract.

## Gates before code

- G0 approval: unified P0 requirements + DECISIONS entries + exact policy examples + candidate base + contract + DB/lifecycle + manifest. Resolve missing discovery skill and SEC-01 scope exception. No feature coding before explicit shared approval.
- G1 baseline: P3 verifies isolated targets/runtime and executes or obtains full baseline evidence, including all required suites. Existing failures get named and reproduced, no repair in legacy tests. No approved known-failure exception exists. Team must explicitly resolve baseline failures/blocks; they cannot silently become allowed.
- G2 cash slice: connect actual authorized Depository balance to engine and web, with approved synthetic test scenarios. No production mock return path.
- G3 P0 completion: targeted tasks and preservation audit pass, native backdated add/edit/delete/import verified after sync; incomplete/unauthorized/sync states proven.
- G4 integration: P3 coordinates full exact-candidate suite + CI; all three review preservation, policy traceability and source quality. No merge/push/PR until applicable authorization and required checks.

## Task ledger and test mapping

Every implementation row includes **RED → GREEN → REFACTOR** (RGR), not just a final test. RED proves the intended missing behavior, not boot/fixture/constant error; GREEN implements minimal approved behavior; REFACTOR stays inside owned scope, reruns new + affected regressions. Record commands, seeds, failure assertion and results. Read `writing-good-tests.md` before writing tests. Names below are new files owned in [09](09_FILE_OWNERSHIP.md).

| Task / owner / dependencies | Supported behavior and RGR work | New test files under `test/` | Existing affected regressions |
| --- | --- | --- | --- |
| T0 / P3 / G0 | Baseline/isolation and contract freeze; no production task or TDD claimed. Share reports; P1/P2 reuse full run | No feature tests during planning; later contract behavior below | All full suites; G-A/B/C/F/I/D/R/U |
| T1 / P3 / G1 | RGR contract validation, exact decimal/nulls/dates/duplicate identity, user-owned profile and exact-date metadata; input revision and principal/exclusion bounds | `models/zakat/contract_test.rb`, `profile_test.rb`, `date_input_test.rb`, `asset_input_test.rb`, `debt_input_test.rb`, `input_writer_test.rb`; `integration/zakat_lifecycle_test.rb` | G-A, G-B; new migration lifecycle only in disposable DB |
| T2 / P2 / frozen v1+G1 | RGR approved cash ownership/lawful exclusions/grouping/threshold, capacity and unknown dominance; deterministic no DB/network; unapproved policy fails closed | `models/zakat/policy_test.rb`, `engine_test.rb` | G-F/G-R (unchanged monetary/report boundary); full Rails project command before completed task |
| T3 / P3 / T1 | RGR authorized exact dated cash snapshot, native closing columns, strict FX/provenance, upstream quality and coherent sync; source no writes | `models/zakat/assessment_reader_test.rb`, `source_quality_test.rb`, `fx_reader_test.rb`; `integration/zakat_authorization_test.rb`, `zakat_preservation_test.rb` | G-A/G-B/G-F/G-I |
| T4 / P1 / frozen v1+G1, integrate T1–3 | RGR authenticated/gated setup, exact-date inputs, included/excluded/review UI, nullable totals, DS accessibility/locale/empty/sync/error states; route/nav additions only | Four `controllers/zakat/*_controller_test.rb`, `models/zakat/presenter_test.rb`, `system/zakat_assessment_test.rb` | G-A/G-U/G-R |
| T5 / P3 / T1–4 | RGR first real cash slice through reader→engine→request; verify actual dated input and independently expected amount, no stub balance/calculator | `integration/zakat_cash_slice_test.rb` | G-A/G-B/G-F; P1 system file verifies rendered slice |
| T6 / P2 / T2 + policy approvals | RGR lunar start/end quotes, confirmed continuity, temporary dip vs depletion/unknown, future anniversary projection, prior-year assessment date; same-kind retained income; threshold not deductible | `models/zakat/engine_test.rb`, `policy_test.rb` | G-B/G-C/G-F |
| T7 / P2 + P3 separate owned files / T2–3 + A-03/04 | P2 RGR personal/rental/operating exclusion, supported vs unsupported category state, qualifying debt/essential needs/group allocation/dedup. P3 RGR reliable investment cash and dated liability evidence; no duplicate component/obligation | P2 `engine_test.rb`; P3 `assessment_reader_test.rb`, `source_quality_test.rb`, `input_writer_test.rb`, `integration/zakat_preservation_test.rb` | G-I/G-D/G-C/G-R |
| T8 / P3 / T5–7; P1 browser part in owned file | RGR real add/edit/date move/delete/import including backdated records → native jobs → historical rows → fresh estimate. Pending/failed/stale/racing sync never false complete. Provider reverse-anchor characterization | `integration/zakat_recalculation_test.rb`; P1 `system/zakat_assessment_test.rb` | G-B/G-C/G-F/G-I/G-U |
| T9 / P3 / T1–8; P1 request edges | RGR ID tampering/revocation/guest/impersonation/deletion/read-only guarantees; SEC-01 redaction only if scope exception approved; no finance/provider/AI/usage side effects | `integration/zakat_authorization_test.rb`, `zakat_lifecycle_test.rb`, `zakat_preservation_test.rb`; P1 owned controller files | G-A/G-U; full audit of allowed edits |
| T10 / P3 integration; P1/P2 own docs / G3 | Full integrated verification, CI evidence, documentation/demo and submission rehearsal. No new behavior without its own RGR cycle | All new tests + all required legacy suites; policy approval examples cross-checked | G4 full suites/encryption/lint/security; no omissions hidden |

T7 lists two owners of a task, **not of a file**: P2 edits only rules-owned files, P3 only data-owned files. All new supported monetary behaviors in FR-04/05 and R01/R02/R04/R05/R06/R11/R12 are mapped above; rejection/review is also tested behavior. TDD does not mean writing feature tests during this planning pass.

## First integrated cash slice (mandatory before P1)

P3 prepares authorized manual Depository with verified opening anchor before assessment, exact-date native closing10,000, deterministic approved threshold5,000 and confirmed period conditions; real data/test fixtures only. P2's approved engine returns250; P1 renders250 with policy/date/source explanation. P3 creates a positive2,000 historical expense using actual transactions endpoint, performs native queued sync with external boundaries stubbed below the real import/materializer, observes dated8,000, then fresh estimate200. Deleting/editing/importing are **separate** T8 cases, not claims from this one add test. P1 verifies native generic sync toast/refresh and selected date persists. No core hook or fake live result.

## Three parallel workstreams after G0/G1

| Partner | First independent work | Handoff / completion |
| --- | --- | --- |
| P1 Product/UI | Contract-backed presentation tests and real DS forms; test-only complete/partial/blocked fixtures from P3 | Route/nav/controller ownership; integrate reader/engine as soon available; actual data in all final/demo flows; product/demo docs |
| P2 Rules | Pure policy/engine RGR using hand-derived approved examples | Stable reasons and engine result; source/rule docs; no DB/UI access or unilateral religious policy |
| P3 Data/Integration | **Sole baseline operator**; schema/metadata/access/dated-source/FX RGR | Shared contract/test data/schema; actual cash slice and historical sync tests; technical/security/lifecycle audit and integrated verification evidence |

Only P3 edits shared contract/schema. Partners coordinate interface change requests instead of editing each other's files. All must use the same pinned tests/dependencies; no new test framework, factories, legacy fixture/helper modification or weakened test expectation.

## Optional work (separate approval and manifest required)

- O1: FR-10 R03/R04/R07/R08 simple metals/trading/resale. First RED for every approved category/alloy/intent/grouping/debt boundary, then minimal implementation and regressions G-F/G-I/G-D. No support claim from unused generic engine branches.
- O2: FR-11 auto-Hawl and monthly chart. First RED for incomplete daily coverage, date-effective ownership/FX/threshold, depletion, independent month-end estimates and no monthly summation; existing history/chart regressions plus Node if JS added.
- O3: FR-12 confirmed immutable assessment revisions/payment intent/allocation/edited-deleted payment reconciliation. Separate schema/privacy/retention plan; RED tests for preservation, revocation including total leakage and payment dedup before code.
- O4: FR-13 off-platform assets. Separate identity/ownership model and tests preventing link/manual duplicates; no fake source balances.
- O5: FR-14/R09/R10 complex modern assets/receivables/crops/livestock remain review, no automatic calculator planned. Any future supported behavior needs approved specialist rule/schedule, distinct contract/units and boundary RGR cases.

If P0 or verification is incomplete, defer optional scope; do not shorten mandatory historical/security/regression gates to meet the demo window. Commit/push/submission/merge remain separately authorized later activities, never automatic outcomes of plan approval.
