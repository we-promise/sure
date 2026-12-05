---
name: regression-guard
description: Protect existing Sure functionality and tests when adding or integrating features. Use before and after implementation, during TDD, and before merging pull requests to detect regressions, audit changes, and verify CI.
---

# Regression Guard — Sure

## Objective

Preserve existing behavior, financial accuracy, security, data integrity, and architecture while implementing the Zakat feature or subsequent additions. Reuse Sure's existing testing infrastructure. A passing suite establishes confidence in covered behavior, not proof that every behavior is correct.

## 1. Required context

Locate and read the repository's `AGENTS.md`, applicable nested instructions, `TESTING_DISCOVERY.md`, and `REGRESSION_BASELINE.md` if available. Read relevant codebase discovery reports (architecture, business logic, data flow, database schema, integration points, reusable services, risks, and testing baseline), approved feature requirements, and Madhhab research where applicable. Reports may be supplied separately from the checkout. Verify their claims against the current repository rather than assuming they are current. If essential requirements or baseline evidence are missing, report the limitation; never invent results or financial rules.

Discovery reference: commit `fc05655241c5e77784a5c0d7409d58169d0cde19` (2026-12-04). Confirm the team's approved baseline SHA before using it. The report identified 1,409 Rails test files including 94 system test files, 36 API documentation spec files, and 15 Node test files. Only the Node suite was executed during discovery (323 passed, zero failed or skipped); Rails and browser results were not established by that report.

## 2. Non-negotiable rules

- Follow existing repository conventions and instructions. Use Minitest for Rails behavior, Capybara/Selenium for browser flows, RSpec/rswag for API documentation, and the existing Node runner for JavaScript.
- Never delete, disable, skip, narrow discovery of, or weaken existing tests to hide failures. Preserve existing helpers, fixtures, cassettes, and expected behavior. Any legitimate baseline test change needs explicit approval and a documented rationale.
- Do not refactor unrelated code, change existing financial rules, introduce dependencies, or modify CI configuration without explicit approval. Review necessary shared integration edits (routes, navigation, authorization, schema) against approved scope.
- Keep Zakat logic isolated where practical. Calculations must not mutate existing financial source records or trigger unrelated provider calls or synchronization. Approved feature-owned persistence is allowed.
- Never reset, seed, migrate, or load a schema into a development or production database. Verify the effective test database and Redis targets before executing test preparation. Use disposable isolated resources and no live provider credentials. Do not expose secrets in logs.
- Do not overwrite or revert unrelated user changes. Do not commit, push, open a PR, or merge unless authorized.
- Never claim tests passed without execution evidence. Do not classify unverified or flaky failures as harmless.

## 3. Shared baseline — once before development

One partner establishes and shares the baseline; the other partners reuse its evidence and approved SHA. Refresh it only through an explicit team decision when the agreed base changes.

1. Record the approved SHA, branch, worktree status, environment, feature flags, timezone, Ruby/Bundler/Node versions, browser version, service image versions, and parallelism settings. Discovery identified Ruby 3.4.13 and Bundler 2.6.7; verify current pins.
2. Prefer Sure's existing devcontainer (`app` service, `/workspace`) with PostgreSQL, Redis, and Selenium, or equivalent GitHub CI. Check dependencies and test isolation. Do not use the demo dataset as test fixtures.
3. Run the full web suites in section 6 and the encryption pass. Record commands, exit codes, test/assertion counts, skips, seeds, durations, failures, and available log/artifact links. Record CI run SHA and job results when using CI.
4. Save a `REGRESSION_BASELINE.md` report in a team-approved location. Keep raw logs outside application source and redact secrets.
5. If the baseline has failures, reproduce them when feasible and record exact test identities and symptoms. Do not repair unrelated baseline defects as part of a feature task. Obtain explicit approval for any known-failure exception; otherwise full verification remains blocked.

The existing Pull Request workflow (`.github/workflows/pr.yml`) calls reusable `ci.yml`. A qualifying PR normally triggers it automatically; an empty or filtered PR may not. Use its manual dispatch if available for the baseline. Verify actual workflow definitions and run results rather than assuming a trigger ran.

## 4. Before every implementation task

- Identify the current task, approved scope, base SHA, current HEAD, and existing worktree changes.
- Map affected dependencies and user flows to existing tests. Use the risk map below as a starting point, not a fixed exhaustive list.
- Record targeted pre-change results using the same test environment intended for post-change verification. If a dependency suite is blocked, report the blocker rather than silently omitting it.
- List intended new files and necessary shared-file edits. Escalate out-of-scope changes before implementation.

### Integration with TDD

When a TDD skill is available, use it to implement new behavior through RED → GREEN → REFACTOR. Write tests from approved requirements, verify that RED fails for the intended missing behavior (not broken infrastructure), implement the smallest appropriate change, then rerun. Refactor only within approved scope. Preserve meaningful assertions. Regression Guard protects existing behavior throughout; TDD does not replace regression verification. A temporary expected RED is not a final failure, but no required new test may remain red at completion.

## 5. After every implementation task — targeted gate

1. Run all new or changed feature tests and the relevant pre-change regression tests.
2. Include controller, policy, integration, view, browser, and JavaScript tests when affected; expand scope for changes to shared infrastructure.
3. Compare results with the pre-change run and shared baseline. Investigate new failures, errors, skips, unexpected changes in counts, and intermittent failures. Reproduce using the same seed and, if necessary, serial execution. Record every attempt; a retry does not erase a failure.
4. Fix regressions in the new implementation. If an existing behavior genuinely needs to change, obtain approval and explicitly document the changed contract.
5. Audit the diff as in section 8. Report `TARGETED PASS`, `FAIL`, or `BLOCKED`. A targeted pass is not merge readiness.

## 6. Verified command reference (from testing discovery)

Run from the repository root in a provisioned environment. Recheck commands against current configuration. The following database preparation is for a **fresh disposable test database only**, after verifying effective connection targets; schema loading can destroy data. Do not repeat it against a populated or shared database unnecessarily.

```bash
RAILS_ENV=test bin/rails db:create
RAILS_ENV=test bin/rails db:schema:load
RAILS_ENV=test bin/rails db:seed
```

Full web verification (execute each command separately and retain its exit status):

```bash
bin/rails test
DISABLE_PARALLELIZATION=true bin/rails test:system
RAILS_ENV=test bundle exec rspec
node --test test/javascript/*_test.mjs test/javascript/utils/*_test.mjs
```

Plain `bin/rails test` does not include system tests, RSpec, or Node. The discovery report found no Node unit test invocation in CI; Biome lint is not a substitute. Run Node separately unless the current CI demonstrably covers it.

Targeted examples:

```bash
bin/rails test test/models/account_test.rb
bin/rails test test/models/balance test/models/holding test/models/loan test/policies
bin/rails test test/controllers/api/v1
RAILS_ENV=test bin/rails test:prepare
DISABLE_PARALLELIZATION=true bin/rails test test/system/accounts_test.rb test/system/property_test.rb
```

The preparation task is needed for focused tests requiring compiled assets because explicit file selection skips normal test preparation. Use `DISABLE_PARALLELIZATION=true` for browser runs and for diagnosing parallel/order-dependent failures. Confirm remote Selenium routing or local Chrome setup.

Targeted encryption pass (Bash, mirrors discovered CI; use disposable values only):

```bash
mapfile -t files < <(grep -rl --include='*_test.rb' 'encryption_ready?' test | sort)
if [ "${#files[@]}" -gt 0 ]; then
  RAILS_ENV=test ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=test \
    ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=test \
    ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=test \
    bin/rails test "${files[@]}"
else
  echo 'Encryption test discovery returned no files; investigate.' >&2
  exit 1
fi
```

Optional coverage: `COVERAGE=true DISABLE_PARALLELIZATION=true bin/rails test` (SimpleCov, `coverage/index.html`). Coverage is not a correctness guarantee.

Run additional suites when affected or required for repository-wide verification: backup E2E (`sh test/shell/sure_backup_e2e.sh`, requires isolated Docker resources), Flutter (`flutter test` from `mobile/` after dependencies), Rust (`cargo test --locked` from `desktop/src-tauri/`), and chart checks documented in discovery. Do not run live LLM evaluations without separate authorization and prerequisites. Report all omitted scopes explicitly.

## 7. Risk-to-test map for Zakat

| Risk / dependency | Representative existing tests (under `test/`) |
|---|---|
| Accounts and visibility | `models/account_test.rb`, `models/account_share_test.rb`, `controllers/accounts_controller_test.rb`, `controllers/api/v1/accounts_controller_test.rb`, `system/accounts_test.rb` |
| Current/historical balances and net worth | `models/account/current_balance_manager_test.rb`, `models/balance/`, `models/balance_sheet_test.rb`, `controllers/api/v1/balances_controller_test.rb` |
| Transactions, splits, transfers | `models/transaction_test.rb`, `models/entry_test.rb`, `models/transfer_test.rb`, `system/transactions_test.rb`, `system/splits_test.rb`, `system/transfers_test.rb` |
| Currency conversion and prices | `models/exchange_rate_test.rb`, `models/exchange_rate/`, `models/security/price_test.rb`, `system/transactions_form_exchange_rate_test.rb` |
| Investments and holdings | `models/investment_test.rb`, `models/investment_statement_test.rb`, `models/holding_test.rb`, `models/holding/`, `system/portfolios_test.rb` |
| Loans, credit cards, properties | `models/loan_test.rb`, `models/loan/`, `models/credit_card_test.rb`, `models/property_test.rb`, `system/loan_overview_test.rb`, `system/property_test.rb` |
| Authentication and family isolation | `controllers/sessions_controller_test.rb`, `controllers/api/v1/base_controller_test.rb`, `policies/account_policy_test.rb`, `policies/family_policy_test.rb`, `models/family_test.rb` |
| Shared navigation, reports, bills, plans | relevant `system/` tests such as `dashboard_customize_test.rb`, `reports_test.rb`, `declare_and_pay_bill_test.rb`, `goals_form_test.rb`, `sidebar_widths_test.rb`, `mobile_bottom_nav_clearance_test.rb` |

Verify paths and inspect assertions before selecting them. Add new isolated feature tests for approved Nisab/Hawl and Madhhab rules, decimal precision, cutoff dates, missing/stale prices and FX, double counting investment cash or transfers, debt eligibility, authentication, account-share permissions, cross-family isolation, and read-only calculations. Assert that source entries, balances, and net worth remain unchanged when appropriate. Use existing fixtures/helpers and deterministic dates and quotes. Do not invent jurisprudence defaults.

## 8. Preservation audit

Set `BASE_SHA` to the verified approved pre-feature commit before running these read-only commands. Compare against both the shared baseline and the task's starting state; earlier approved changes are not automatically unauthorized.

```bash
git status --short
git diff --name-status --no-renames "$BASE_SHA" --
git diff --stat "$BASE_SHA" --
git diff --no-renames "$BASE_SHA" -- test/ spec/ mobile/test/ desktop/src-tauri/tests/ charts/sure/tests/ charts/sure/templates/tests/ .github/workflows/ Gemfile Gemfile.lock .rspec config/ .devcontainer/ AGENTS.md
git ls-files --others --exclude-standard
git log --oneline --name-status --no-renames "$BASE_SHA"..HEAD -- test/ spec/ .github/workflows/
```

Inspect new/untracked files, ignored test additions if discovery counts change, staged and unstaged changes, migrations/schema, routes/navigation, dependencies, shared helpers/fixtures/cassettes, and runner configuration. Look for skip additions, reduced assertions, altered expected values, narrower test globs, and security or scoping changes. Review all existing-file changes against approved scope. A clean working tree alone does not prove preservation. Never automatically revert user changes.

## 9. Before merge — full gate

- Run or obtain evidence for all full web suites and encryption checks from section 6 at the exact candidate revision or tested merge revision, including new feature tests. Reuse equivalent CI evidence to avoid unnecessary duplicate full local runs.
- Inspect GitHub Actions results for the existing PR workflow, especially aggregate `test_unit` and `test_system`, plus applicable API documentation, lint, and security jobs. Verify actual check names, shard completion, and required status checks. CodeRabbit and Pipelock alone are not regression verification.
- Check that tests ran, not merely that the PR is green or a job was skipped. If no run appears, inspect path filters, event triggers, permissions, and fork settings; use existing manual dispatch when appropriate. Do not edit workflows without approval.
- Run missing suites separately. A manual baseline run does not substitute for testing the latest feature revision.
- Audit scope and compare with baseline. Require branch protection and passing required checks where available; report missing enforcement. Do not merge on failed, canceled, pending, or unverified required checks.
- Repeat full verification after integrating the partners' branches, using the combined code. If `main` changes, update and reverify the candidate as appropriate.

## 10. Required report and status

Use this compact report after every task and a complete version before merge:

```markdown
# Regression Guard Report
- Gate: baseline / targeted / full / integration
- Approved baseline SHA:
- Candidate SHA and working-tree state:
- Scope and affected dependencies:
- Environment and test isolation:
- Changed files / approved shared changes:

| Suite / command | Revision / seed | Exit code | Tests / assertions | Failures / errors / skips | Duration / evidence |
|---|---|---|---|---|---|

- New feature tests and TDD evidence:
- Pre-existing failures and approved exceptions:
- Newly introduced failures or unexplained skips:
- Preservation audit findings:
- CI run links and required checks:
- Untested scope / blockers:
- Final status: TARGETED PASS / PASS / FAIL / BLOCKED
- Merge readiness: YES / NO / NOT APPLICABLE
```

**TARGETED PASS:** Required task-level tests ran and passed (or only approved, reproduced baseline exceptions remain), with no unauthorized changes. Does not authorize merge.

**PASS:** Full required verification for the declared scope is complete, new tests pass, no new failures/errors/unexplained skips exist, baseline exceptions are explicitly approved, the audit is clean, and required CI checks pass for the candidate when merging.

**FAIL:** A regression, failed new test, unauthorized change, or other confirmed violation is present. Report it and repair within approved scope.

**BLOCKED:** Required evidence, test environment, requirements, baseline approval, or CI results are unavailable or incomplete. Report precisely what is missing and how to resolve it. If a confirmed regression also exists, report FAIL and list remaining blockers.

Never describe a scoped web PASS as repository-wide verification when mobile, desktop, deployment, chart, or other suites were not run.
