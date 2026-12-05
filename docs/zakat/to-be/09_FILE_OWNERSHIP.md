# 09 — Exclusive file ownership and edit allowlist

Proposed ownership, not authorization to implement. Partner identities are the existing research roles: **P1 Product/UI; P2 Rules; P3 Data/Integration.** No file has two editors. Reviews do not grant edit ownership. Work from the same explicitly approved base/contract; no branch/worktree creation occurred here.

## Exact new P0 paths

| Exclusive owner | New paths (each path reserved to this owner) |
| --- | --- |
| P1 | `app/controllers/zakat/base_controller.rb`; `app/controllers/zakat/assessments_controller.rb`; `app/controllers/zakat/profiles_controller.rb`; `app/controllers/zakat/asset_inputs_controller.rb`; `app/controllers/zakat/debt_inputs_controller.rb` |
| P1 | `app/models/zakat/presenter.rb`; `app/views/zakat/assessments/show.html.erb`; `app/views/zakat/assessments/_breakdown.html.erb`; `app/views/zakat/profiles/edit.html.erb`; `app/views/zakat/profiles/_form.html.erb`; `app/views/zakat/asset_inputs/_form.html.erb`; `app/views/zakat/debt_inputs/_form.html.erb` |
| P1 | `config/locales/views/zakat/en.yml`; `config/locales/views/zakat/ar.yml` (English fallback exists; team reviews Arabic copy); `test/controllers/zakat/assessments_controller_test.rb`; `test/controllers/zakat/profiles_controller_test.rb`; `test/controllers/zakat/asset_inputs_controller_test.rb`; `test/controllers/zakat/debt_inputs_controller_test.rb`; `test/models/zakat/presenter_test.rb`; `test/system/zakat_assessment_test.rb`; `docs/zakat/product.md`; `docs/zakat/demo.md` |
| P2 | `app/models/zakat/policy.rb`; `app/models/zakat/engine.rb`; `app/models/zakat/reason_codes.rb`; `test/models/zakat/policy_test.rb`; `test/models/zakat/engine_test.rb`; `docs/zakat/rules.md` |
| P3 | `app/models/zakat/contract.rb`; `app/models/zakat/profile.rb`; `app/models/zakat/date_input.rb`; `app/models/zakat/asset_input.rb`; `app/models/zakat/debt_input.rb`; `app/models/zakat/input_writer.rb`; `app/models/zakat/assessment_reader.rb`; `app/models/zakat/source_quality.rb`; `app/models/zakat/fx_reader.rb` |
| P3 | `db/migrate/20261205020000_create_zakat_inputs.rb`; `test/models/zakat/contract_test.rb`; `test/models/zakat/profile_test.rb`; `test/models/zakat/date_input_test.rb`; `test/models/zakat/asset_input_test.rb`; `test/models/zakat/debt_input_test.rb`; `test/models/zakat/input_writer_test.rb`; `test/models/zakat/assessment_reader_test.rb`; `test/models/zakat/source_quality_test.rb`; `test/models/zakat/fx_reader_test.rb` |
| P3 | `test/integration/zakat_cash_slice_test.rb`; `test/integration/zakat_recalculation_test.rb`; `test/integration/zakat_authorization_test.rb`; `test/integration/zakat_preservation_test.rb`; `test/integration/zakat_lifecycle_test.rb`; `test/support/zakat_test_data.rb`; `docs/zakat/architecture.md`; `docs/zakat/verification.md` |

No new global test helper registration: feature tests explicitly require `test/support/zakat_test_data.rb`. Use existing fixtures plus test-local edge cases; add no legacy fixture or cassette edits. P3 owns shared test data; P1/P2 request additions rather than edit it. No speculative components/JavaScript files reserved because P0 reuses DS/native sync refresh without new JS.

## Individually justified existing-file allowlist — three paths only

| Existing path | Sole editor | Exact allowed addition after approval | Required reviewer / protection |
| --- | --- | --- | --- |
| `config/routes.rb` | P1 | Namespaced web `zakat` singular `assessment` show, singular `profile` edit/update, `asset_inputs` update with `param: :account_id`, `debt_inputs` update with `param: :account_id`; feature writer upserts an exact-date row through that authorized source. Preserve every existing route/order/constraint; no API additions | P3 reviews routing/auth and path uniqueness; all new routes use new gated base controller |
| `app/views/layouts/application.html.erb` | P1 | One new fully-qualified localized Zakat nav hash in existing standard nav array, per-user preview-gated if approved; no finance query or existing item mutation. Intro layout direct URL access remains; adding intro nav requires revised approval | P3 security + P1 design review; desktop/mobile/width/overflow tests |
| `db/schema.rb` | P3 | Rails-generated four feature tables, indexes/checks/FKs and schema version, from single new migration; no unrelated churn | P1/P2 review source table invariance, migration/lifecycle evidence |

Localization uses **new** feature files and fully qualified keys (`zakat.navigation.label`); no existing locale file edits. No `Account`, `User`, `Family`, Current, policy, authentication, finance calculator, sync/import/job, API, assistant/MCP, global CSS, DS primitive, manifest, runner, CI or existing test/helper/fixture modification is permitted. Pre-existing generated CSS status is not on allowlist.

**SEC-01 proposed exception, not on the authorized allowlist:** `config/initializers/filter_parameter_logging.rb`, exclusive editor **P3**, one additive `:zakat` root filter so new ownership/debt/quote forms are redacted before request logging. Privacy/maintainer and all three partners must approve this precise NFR-03 scope amendment; see10. It does not change an existing test or finance calculation. If approval is absent, metadata-write implementation/release stays blocked pending an approved equivalent protection. No initializer was edited during planning. New base-controller callback suppression stays in P1's new file and changes no shared concern.

## Shared document ownership after approval

P3 alone edits `docs/zakat/to-be/DATA_CONTRACT.md`, `06_ARCHITECTURE.md`, `08_DATABASE_PLAN.md`, `09_FILE_OWNERSHIP.md`, `12_IMPLEMENTATION_PLAN.md`, `13_TEST_REGRESSION_PLAN.md`, `REGRESSION_BASELINE.md`, `02_BASELINE_DRIFT.md`, `03_EXISTING_FUNCTIONALITY.md`, `04_REUSE_MAP.md`, `10_SECURITY_PRIVACY.md`. P2 alone edits `DECISIONS.md`, `07_ASSET_DATA_MAPPING.md`. P1 alone edits `01_CONTEXT_INVENTORY.md`, `05_FEATURE_GAPS.md`, `14_ACCEPTANCE_TRACEABILITY.md`. Policy approval belongs to humans; P2 records evidence without inventing consent.

## Parallel coordination and integration

- Approve P0 requirements, policies, base, contract and this manifest before branches. Proposed branches `feature/zakat` integration, `zakat/ui`, `zakat/rules`, `zakat/data`; create only in later authorized work. Worktree alone does not isolate DB, Redis or ports.
- P3 is the sole shared baseline operator; P1/P2 reuse its exact logs/SHA/environment. Each partner runs its own required new/targeted/task suites; P3 coordinates one full integrated run to avoid redundant full integration runs. TDD still requires project command evidence before each completed implementation task (reuse only equivalent exact-revision evidence).
- Contract/reason changes: request → P3 contract edit + P2 reason edit in owned files → other partner reviews consumers → approve revised contract → implementation. Never create parallel alternate calculators/contracts.
- First cash slice integrates contract + reader/persistence + engine + UI before optional scope. P3 coordinates integration; P1 remains route/nav editor and P3 schema editor even during conflict resolution. Do not merge overlapping alternate schema dumps.
- Any extra file or existing edit requires an amended manifest and explicit team approval before coding. No silent ownership transfer, broad formatting or lint autocorrection outside allowlist. All three review preservation audit and integrated results before merge authorization.
