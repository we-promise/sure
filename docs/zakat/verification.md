# Zakat verification handoff

**UNVERIFIED.** Regression, feature, browser, encryption, migration and release checks are deferred to the testing team. Use an isolated database with the repository’s standard CI services and environment. Record the exact tested revision and all results before merge. The original baseline reference is `fc05655241c5e77784a5c0d7409d58169d0cde19`. Prior clean-snapshot Node results and Windows line-ending failures are recorded in the baseline. [Baseline](to-be/REGRESSION_BASELINE.md)

## Focused checks in the test environment

```bash
RAILS_ENV=test bin/rails test:prepare
RAILS_ENV=test bin/rails test test/models/zakat test/controllers/zakat test/integration/zakat*_test.rb
RAILS_ENV=test DISABLE_PARALLELIZATION=true bin/rails test test/system/zakat_assessment_test.rb
```

Run the migration apply, rollback and reapply in a disposable test database that has the prior schema. Compare the generated schema with `db/schema.rb`, including all four tables, UUID defaults, constraint names, indexes and cascading foreign keys. Check the lifecycle tests and verify the rollback’s impact on an isolated fixture before considering a populated environment.

## Full pre-merge checks

```bash
RAILS_ENV=test bin/rails test
RAILS_ENV=test DISABLE_PARALLELIZATION=true bin/rails test:system
RAILS_ENV=test bundle exec rspec
node --test test/javascript/*_test.mjs test/javascript/utils/*_test.mjs
bin/rubocop -f github
bundle exec erb_lint ./app/**/*.erb
npm run lint
bin/brakeman --no-pager
```

Confirm every `test_unit` and `test_system` shard and aggregate check, the encryption run with ephemeral keys, API documentation specs, Ruby and JavaScript lint, Brakeman and dependency scans in the existing CI workflow. The test plan lists existing finance, access, import and sync regressions for the handoff and the separate Node check. [CI workflow](../../.github/workflows/ci.yml), [Regression plan](to-be/13_TEST_REGRESSION_PLAN.md)

The new tests cover the private metadata writer, dated evidence and FX, Hanafi cash arithmetic under a test-only policy, request filtering and authorization, source preservation after annotations, lifecycle, real native history changes and the browser’s handling of an actual sync stream message. The browser test delivers the captured message through Turbo because the test Cable adapter records broadcasts. Verify real transport and mobile overflow in the preview environment with the standard layout.
