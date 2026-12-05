# Zakat implementation progress

## Phase 1 — Foundation

- Added the four private input tables, exact-date models, typed v1 contract, and revision-checked metadata writer.
- Files added under `db/migrate/`, `app/models/zakat/`, and `docs/zakat/`.
- Next task: connect authorized closing balances, dated currency rates, and source quality checks.
- Verification: **UNVERIFIED**. Automated suites and migration execution are deferred.

## Phase 2 — Financial data

- Added the authorized live reader, native closing balance selection, source-quality checks and exact-date stored FX.
- Added `assessment_reader.rb`, `source_quality.rb`, and `fx_reader.rb` under `app/models/zakat/`.
- Next task: calculate and explain the supported cash base, and gate complete estimates on approved policy and evidence.

## Phase 3 — Calculation

- Added the pure cash engine, structured breakdown, lunar endpoint and continuity rules, and policy-gated debt/threshold logic.
- Added `policy.rb`, `engine.rb`, and `reason_codes.rb`. The production policy registry remains empty pending a reviewed Hanafi policy record.
- Next task: connect the reader and engine to authenticated Sure pages and forms.

## Phase 4 — Web interface

- Connected the live Zakat page and dated setup, asset and debt forms to the preview-gated Sure layout.
- Added Zakat controllers, presenter, views and locale files. Updated `config/routes.rb` and the application navigation. The schema snapshot mirrors the migration and still needs comparison with a PostgreSQL-generated dump.
- Next task: review native synchronization and verify authorization, privacy and historical integration in test code.

## Phase 5 — Historical integration

- The Zakat GET reads fresh source rows and uses the application’s native sync-completion toast to refresh the selected URL. Pending, failed and stale account runs are surfaced with their existing state.
- Next task: cover the real transaction, balance-update and import paths in regression tests.

## Phase 6 — Privacy and preservation

- Scoped reads and writes to active access and the effective user. Added revision checks, request redaction and private response cache controls. Native finance code, providers, dependencies and test infrastructure are unchanged.
- The only existing paths edited were the schema, routes, navigation layout and approved parameter filter initializer.
- Next task: finish the focused coverage, demo and verification handoff.

## Phase 7 — Handoff

- Added feature coverage under `test/models/zakat/`, `test/controllers/zakat/`, `test/integration/zakat*_test.rb`, `test/system/zakat_assessment_test.rb`, and `test/support/zakat_test_data.rb`.
- Added `product.md`, `rules.md`, `architecture.md`, `demo.md`, and `verification.md` under `docs/zakat/`.
- Current status: integrated cash preview implemented. Complete production estimates and policy-dependent deductions await the approvals in [rules.md](rules.md). Source histories with insufficient evidence remain in review.
- **UNVERIFIED**: all new and existing automated suites, browser behavior, migration apply/rollback, generated-schema comparison and CI. No RED/GREEN results recorded.
- Static audit: the working changes match the approved manifest, the four new tables leave existing schema text intact, and the English and Arabic locale keys and interpolations match.
- Next task: the testing team applies the migration in a disposable test database and runs the focused checks in [verification.md](verification.md), followed by the existing full gates at the authorized candidate revision.
