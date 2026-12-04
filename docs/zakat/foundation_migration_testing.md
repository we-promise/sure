# R08/R09 foundation migration — draft R11 implementation

Based on the R07–R09 database and security designs. Target: Sure Rails 8.1, PostgreSQL, UUID identities. This is an additive schema candidate, not a completed R10 contract or full R11 implementation. No seed rows, religious decisions, ownership assumptions, new routes or changes to existing monetary facts. The only changes to existing tables are two composite unique indexes needed for tenant-qualified foreign keys. PostgreSQL `btree_gist` is required for exclusion constraints. The migration rolls back its new tables/indexes but intentionally leaves this shared extension enabled. Run only on a disposable/test database first; do not roll back a database containing real Zakat records.

## Test cases included

`test/zakat/foundation_constraints_test.rb` uses Rails transactional fixtures and synthetic financial values. It checks all nine tables, UUID keys, preference defaults, uniqueness, cross-family foreign keys, invalid school/currency shape, ownership fraction and evidence, interval overlaps, positive finite nisab and exact decimal storage, incomplete assessment results, idempotency, item validity, and audit actor scope. The test enforces the `sure_test` database name. Existing tests in `test/zakat` should also run as regression tests. Never run the test suite against development or production; Sure's database configuration can reuse POSTGRES_DB across environments.

## Verification status

Ruby syntax checked before packaging. Full Rails/PostgreSQL migration, rollback, reload and test execution have not been performed by the package author. Run them in the actual Docker environment. Keep generated db/schema.rb in the same commit after successful migration and review the diff. If another migration is pending, coordinate rather than commit unrelated schema changes.

## Remaining gates before enabling any Zakat writes

- Confirm R10 names, enum/status values, digest format, reason codes, calendar and evidence contracts. Proposed status labels here are not a finalized public API.
- Resolve account/user deletion and export integration before real records are created; foreign keys currently restrict deletion of referenced parents rather than silently losing private evidence.
- Implement a serialized ownership write service or DB trigger to enforce cross-participant fraction sums over every affected interval; the exclusion constraints here only prevent overlap for the same profile/account. Add concurrency tests before enabling writes.
- Enforce authorization on every read/write, approved version and source consistency, immutability, evidence JSON content/size, currency registry and decimal input bounds in the application. DB checks do not replace these checks. Add integration tests for cross-user access, revocation, CSRF, SSRF, jobs, audit protection, retention, and calculation replay as those components are implemented.
- No production rollout or claim of completed security testing until these gates pass.
