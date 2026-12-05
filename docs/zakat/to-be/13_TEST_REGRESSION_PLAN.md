# 13 — TDD, regression and integration verification

Use existing Minitest/fixtures/Mocha/WebMock/VCR, Capybara/Selenium and Node runner only. RSpec/rswag remains documentation-only; no new API endpoint in proposed P0. Never edit/delete/skip/weaken existing tests, helpers, fixtures, cassettes, discovery globs or CI. Current baseline is **not green**; [REGRESSION_BASELINE](REGRESSION_BASELINE.md) records305/323 Node pass,18 reproduced failures and all unexecuted scopes. TDD starts during approved implementation, not planning.

## Shared baseline and environment gate

P3 alone operates shared baseline/full integration verification; P1/P2 reuse reports tied to exact SHA/environment. Record candidate/reference SHA, dirty files and diff, Ruby/Bundler/Node/browser versions, actual Postgres/Redis/Selenium image versions/digests, timezone/flags, workers/shards, seeds, raw logs/screenshots and CI links. Verify **resolved** DB/Redis targets and parallel worker DBs first: .env/DATABASE_URL/POSTGRES_DB can override configuration. No secrets/logged environment dump, live credentials, production mounts or demo data. Worktree/RAILS_ENV=test alone is not isolation.

Preferred existing devcontainer app `/workspace` plus isolated DB/Redis/Selenium, or existing CI at approved SHA. No containers are currently running, Ruby/Bundler absent on host. Provisioning/install/schema-load/seed/migration work is not performed by this plan. If explicitly authorized later for a **fresh disposable test DB**, documented reference is `RAILS_ENV=test bin/rails db:create`, then `RAILS_ENV=test bin/rails db:schema:load`, then `RAILS_ENV=test bin/rails db:seed`, separately with verified targets. Never run against populated/shared/development/production DB. Existing assets may be compiled by test preparation; do that in isolated test checkout and audit generated changes.

## Full web command reference (Bash in provisioned test environment)

Set verified test-only environment for each process, including `RAILS_ENV=test`; run each command separately, preserve exit status, do not pipe into a command that masks failures:

```bash
bin/rails test
DISABLE_PARALLELIZATION=true bin/rails test:system
RAILS_ENV=test bundle exec rspec
node --test test/javascript/*_test.mjs test/javascript/utils/*_test.mjs
```

Plain Rails test omits system/RSpec/Node. Node is absent from current CI invocation, so run it separately on base and candidate. Existing docs specs must still run even though P0 changes no API. For focused browser files first run `RAILS_ENV=test bin/rails test:prepare` in disposable test checkout because direct selection skips normal preparation. For focused other asset-dependent tests use the same preparation. System always serial, with verified remote Selenium or compatible local browser and unique Capybara port.

Encryption pass (same disposable keys/pattern as CI; no credentials access):

```bash
mapfile -t files < <(grep -rl --include='*_test.rb' 'encryption_ready?' test | sort)
if [ "${#files[@]}" -eq 0 ]; then
  echo 'No encryption tests discovered; investigate.' >&2
  exit 1
fi
RAILS_ENV=test ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=test \
  ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=test \
  ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=test \
  bin/rails test "${files[@]}"
```

Optional coverage does not replace correctness/RED evidence. Ancillary backup E2E (`sh test/shell/sure_backup_e2e.sh`), Flutter (`flutter test` from mobile), Rust (`cargo test --locked` in desktop/src-tauri), Helm/chart checks remain explicitly unexecuted here. Run if impacted/required by actual CI; no claim of repository-wide PASS from web-only checks. Live LLM evaluations require separate authorization and are not proposed.

## Targeted existing regression sets (paths verified, under `test/`)

Run `RAILS_ENV=test bin/rails test <paths>` with the full files/directories listed for the affected task, not only conveniently passing tests. Review nearby assertions before coding. Baseline and post-change use same environment; file selection here defines targeted gates only, never replaces full suite.

| Gate | Existing paths / protected behavior |
| --- | --- |
| G-A access/auth | `models/account_test.rb`, `models/account_share_test.rb`, `models/family_test.rb`, `policies/account_policy_test.rb`, `policies/family_policy_test.rb`, `controllers/accounts_controller_test.rb`, `controllers/sessions_controller_test.rb`, `controllers/impersonation_sessions_controller_test.rb`, `controllers/api/v1/base_controller_test.rb`, `controllers/api/v1/accounts_controller_test.rb`, `controllers/api/v1/holdings_controller_test.rb`; private/share/family restrictions |
| G-B balance/history | `models/balance/`, `models/account/current_balance_manager_test.rb`, `models/account/syncer_test.rb`, `models/balance_sheet_test.rb`, `controllers/api/v1/balances_controller_test.rb`; generated close, locks, incremental/pre-anchor preservation and future row exclusion |
| G-C changes/import/transfers | `models/entry_test.rb`, `models/transaction_test.rb`, `models/transfer_test.rb`, `models/import_test.rb`, `models/transaction_import_test.rb`, `controllers/transactions_controller_test.rb`, `controllers/imports_controller_test.rb`, `jobs/import_job_test.rb`, `jobs/sync_job_test.rb`; idempotence, actual source writes and native sync |
| G-F currency/pricing | `models/exchange_rate_test.rb`, `models/exchange_rate/`, `models/security/price_test.rb`, `integration/mixed_currency_test.rb`; positive rates/lookup behavior/currency mismatch guard |
| G-I investments | `models/investment_test.rb`, `models/investment_statement_test.rb`, `models/holding_test.rb`, `models/holding/`; cash vs holdings, stale values, snapshots/quantities |
| G-D debt | `models/loan_test.rb`, `models/loan/`, `models/credit_card_test.rb`, `models/recurring_transaction_test.rb`, `models/recurring_occurrence_test.rb`, `models/property_test.rb`; source principal/statement/schedule semantics |
| G-R reports/plans | `models/income_statement_test.rb`, `controllers/reports_controller_test.rb`, `controllers/goals_controller_test.rb`, `models/budget_test.rb`, `models/goal_test.rb`; no report exclusion/preference/goal semantic changes |
| G-U browser/navigation | Serial system files `system/accounts_test.rb`, `system/transactions_test.rb`, `system/splits_test.rb`, `system/transfers_test.rb`, `system/transactions_form_exchange_rate_test.rb`, `system/portfolios_test.rb`, `system/property_test.rb`, `system/loan_overview_test.rb`, `system/reports_test.rb`, `system/declare_and_pay_bill_test.rb`, `system/goals_form_test.rb`, `system/dashboard_customize_test.rb`, `system/sidebar_widths_test.rb`, `system/mobile_bottom_nav_clearance_test.rb` as affected; full system suite before integration approval |

Important existing assertions inspected: Materializer lock before holding writes, preservation before incremental window and future-row exclusion; account-share same-family/permission uniqueness; InvestmentStatement omission/stale-FX/including-cash weighting; mixed-currency sync/transfer/page/API tests; TransactionImport signage/idempotent import behavior. Existing stale/fallback assertions are **preserved**, not changed to enforce new Zakat rules. New wrapper tests prove stricter Zakat handling alongside them.

## New supported-behavior matrix and RED obligations

Task IDs map to [12](12_IMPLEMENTATION_PLAN.md); exact new files map to [09](09_FILE_OWNERSHIP.md). Each individual row/edge gets its own minimal test/expected behavior and observed intended RED before production changes. Independently hand-check expected numbers; do not compute expected with Engine/reader helpers. Mock only external boundaries, retaining source persistence/sync behavior needed by assertions.

| Behavior / edge | New coverage / task | Regression |
| --- | --- | --- |
| Cash12,000→300; exact Nisab8,000→200;7,999→0 only complete; threshold never subtracted | Policy/engine tests; T2/T6; AC-02 | G-F/G-R |
| 12,000 less2,000 attributable prohibited remainder→250; percentage/share/exclusions once, invalid overlaps/bounds | Engine/writer tests; T1/T2; AC-01/02 | G-A/G-F |
| Start10,000,dip6,000,end10,000,threshold8,000 with confirmed no depletion→250; depletion vs debt-net-zero/unknown/closed account; start/end dated quote differences | Engine/quality tests; T6; AC-03 | G-B/G-F |
| User-confirmed lunar dates, insufficient/contradictory history, future anniversary projection, dates after anniversary use due-date facts, prior years separate | Policy/engine/reader; T3/T6; AC-03 | G-B/G-C |
| Same-kind retained salary/gift/inheritance aggregate8,000+2,000+2,000→300; no duplicate profit/rent/dividend addition | Engine/reader/preservation; T6/T7; AC-03/05 | G-C/G-I/G-R |
| Personal home/car/operating asset exclusion; rental building excluded, retained rent cash once; resale unknown review | Engine/reader; T7; AC-04 | G-D/G-R |
| 20,000−5,000 eligible debt→375;12,000−5,000 below threshold; principal cap, interest/settled/future rejection; no loan/bill/payment duplication | Engine/writer/reader; T1/T7; AC-04 | G-D/G-C |
| Dated closing component not opening/current value; manual forward and linked reverse anchors; pending/future/split/report exclusion/goals don't create duplicate wealth | Reader/cash-slice/preservation; T3/T5/T7; AC-05 | G-B/G-C/G-R |
| Investment15,000=cash3,000+holdings12,000; cash-only partial not27,000; stale provider quantity/anchor mismatch/upstream parity/missing entry FX review | Reader/quality; T3/T7; AC-05 | G-I/G-B/G-F |
| Stored positive finite FX, same-currency identity, no future/stale/missing/NaN/zero/negative rate; no provider lookup/cache write, original source/provenance retained | FX/quality/contract; T1/T3; AC-05 | G-F/G-B |
| Duplicate component/obligation rejected; null not zero; all unsupported categories visible, no due/paid masking uncertainty; deterministic/no clock/DB/network engine | Contract/engine/presenter/request; T1/T2/T4 | G-A/G-F |
| Read-only GET and Zakat metadata writes; no AutoSync/AI/usage/provider work, source rows/timestamps/net worth unchanged | Preservation/request; T4/T9; AC-07 | G-A/G-B/G-R |
| Guest/auth/preview/effective impersonation; cross-family/same-family private/read-only/shared/revoked; nested tampering; history and validation rerender safe; account/user/family delete | Authorization/lifecycle/controller; T1/T9; AC-07 | G-A/G-U |
| Actual filtered log/error privacy sentinel, no private family broadcast; SEC-01 explicit approval required | Authorization/preservation/controller; T9 | G-A |
| Setup/locale/empty/loading/failed/stale/partial/complete/keyboard/scroll/mobile states, selected date refresh, input lost-update errors | Presenter/controller/new system; T4/T8 | G-U/G-R |
| Apply/rollback/reapply feature migration, source schema/data unchanged, cascade lifecycle does not block legacy delete | New lifecycle integration + isolated migration procedure; T1/T9 | G-A/G-B |

## Mandatory real historical recalculation protocol (T8 / AC-06)

For each separate add, amount edit, date move, delete, CSV import case: authenticated manual Depository, trusted opening anchor before cutoff, no later valuation resetting the test amount, same-currency deterministic facts, fixed hypothetical threshold5,000 and approved confirmed period conditions. Establish actual historical10,000 and estimate250. Use native transaction HTTP workflow (positive2,000 expense), observe pending sync, drain native jobs at external boundary only, assert materialized historical8,000 and new request200. Edit to1,000 gives9,000→225; deletion returns10,000→250; moving a date across cutoff tests both old/new affected dates. CSV import uses actual Import/TransactionImport publication via ImportJob and resulting SyncJob path, not a fabricated Balance row. Use existing test import utilities, no demo fixture.

Verify account/entry/valuation/holding rows read by Zakat remain unchanged after calculation; compare source rows after native sync to immediately after Zakat read, **not before vs after the intentional expense**. Same-owner transfer4,000 preserves aggregate10,000; add split/goal/report flags separately. Provider linked reverse anchor case separately asserts source's actual behavior and historical rows; do not force expense arithmetic against anchored today's total. Pending/failed/stale/racing jobs and incomplete historical/FX inputs must yield review. If these paths cannot be proven, FR-08 is blocked even when pure engine examples pass.

## Task completion, preservation and CI gates

Before each task: record scope/base/current status, relevant pre-change G-* results, new tests and intended existing edits. RED→GREEN→REFACTOR logs plus targeted new/G-* pass are mandatory; also run project `bin/rails test` before declaring an implementation task done per TDD skill (equivalent evidence only for exact code revision). P3 alone owns shared baseline, which is distinct from each task's final verification. Never silently discard pre-existing failures or count unexecuted tests as pass.

After integration, P3 runs all full web commands/encryption plus repository pre-PR checks: `bin/rubocop -f github`, `bundle exec erb_lint ./app/**/*.erb`, `npm run lint`, `bin/brakeman --no-pager`; `npm run format:check` when formatting affected; `bundle exec bundler-audit check --update` and current importmap audit per CI. The development guide prints RuboCop/ERB commands with `-a`; this task's explicit prohibition on modifying legacy tests/out-of-scope files takes precedence over automatic correction. Use the non-mutating lint checks above, correct only approved feature-owned files and rerun; never run broad autocorrection over existing tests/application files. No required lint/security scope is omitted. Planning executes none of these checks or corrections.

Verify actual [.github/workflows/pr.yml](../../../.github/workflows/pr.yml) → [ci.yml](../../../.github/workflows/ci.yml): `scan_ruby` Brakeman+bundler-audit; `scan_js` importmap audit with optional continue-on-error controlled by reusable workflow input; `lint`; `lint_js`; **2 unit shards + aggregate `test_unit`**, encryption on first unit shard; `test_api_docs`; **3 system shards + aggregate `test_system`**. PR workflow supports `workflow_dispatch`; reusable CI itself is workflow_call. No Node unit command or local ERB lint in CI. Inspect all shard results/counts and encryption step, not merely green aggregate badges. Actual branch-protection required-check configuration is unverified; P3 obtains it and reports enforcement gaps. No CI run was inspected/executed here.

Read-only audit at task start/end and exact integrated candidate (Bash; BASE_SHA must be team-approved):

```bash
git status --short
git diff --name-status --no-renames "$BASE_SHA" --
git diff --stat "$BASE_SHA" --
git diff --cached --name-status
git diff --no-renames "$BASE_SHA" -- test/ spec/ mobile/test/ desktop/src-tauri/tests/ charts/sure/tests/ charts/sure/templates/tests/ .github/workflows/ Gemfile Gemfile.lock .rspec config/ .devcontainer/ AGENTS.md
git ls-files --others --exclude-standard
git log --oneline --name-status --no-renames "$BASE_SHA"..HEAD -- test/ spec/ .github/workflows/
```

Compare with starting dirty/untracked fingerprints, include new/ignored files, migrations/schema, callback/config/router/nav/dependency edits and assertion/skip/count changes. Full baseline failures need explicit approved exceptions or remain blocking; retries preserve first failure and original seed. Report **TARGETED PASS / PASS / FAIL / BLOCKED** with scope, environment, command/exit/count/seed/duration/logs, new RGR evidence, exceptions, preservation findings, CI links, untested scopes and merge readiness. Full latest integrated revision verification is mandatory before merge; rerun after relevant main/integration changes. No failed/canceled/pending/skipped required check authorizes merge.
