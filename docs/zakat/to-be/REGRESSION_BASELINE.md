# Regression Guard Report — pre-implementation candidate baseline

- Gate: **baseline**; date 2026-12-05 Asia/Hebron.
- Approved baseline SHA: **not yet approved**. Candidate/discovery/current SHA `fc05655241c5e77784a5c0d7409d58169d0cde19`, branch `main`.
- Candidate working tree: pre-existing generated CSS `M` status (content diff empty), `.agents/` and supplied `docs/zakat/` untracked; planning adds only new TO-BE Markdown. No production/test implementation, commit or push.
- Scope: preserve web finance/auth/tenancy/financial precision/sync/import and all existing tests. P3 is proposed **sole shared baseline operator**; this planning agent performed one safe Node run and a focused reproduction only. P1/P2 reuse evidence, not duplicate full baseline runs.
- Environment: Windows PowerShell, workspace `C:\forhill\sure`, host timezone `West Bank Standard Time`; user-facing zone Asia/Hebron. Node **v24.22.2**, Docker client **29.10.1**. Ruby/Bundler absent from shell PATH; declared pins Ruby **3.4.13**, Bundler **2.6.7**, Rails **8.1**. RAILS_ENV/DISABLE_PARALLELIZATION/TZ/COVERAGE absent in inspected host process; Rails feature flags not loaded. Node default process parallelism, no seed supplied; assertions not reported by Node runner.
- Test isolation: Node tests use filesystem reads and in-process fake browser contexts, no Rails boot/database/provider credentials. No Rails connection established. Sandboxed Docker/WSL inspection was denied; permitted elevated **read-only** `docker --config C:/forhill/sure/docs/zakat ps --format '{{.Names}}|{{.Image}}|{{.Status}}'` returned exit0 with no running containers. No service start/install/setup/database commands were executed. Postgres/Redis target, browser version and running image digests are **unverified**.
- Declared devcontainer services: app at `/workspace`, `pgvector/pgvector:pg18-trixie`, `redis:latest`, `selenium/standalone-chromium:latest`; tags are not observed runtime versions. DB config reads POSTGRES_DB for **all** environments; an environment name alone does not establish isolation.

| Suite / command | Revision / seed | Exit | Tests / assertions | Failures / errors / skips | Duration / evidence |
| --- | --- | --- | --- | --- | --- |
| `node --test test/javascript/*_test.mjs test/javascript/utils/*_test.mjs` | Candidate SHA + current Windows CRLF checkout; no seed | **1** | **323 tests, 53 suites; 305 pass**; assertions not exposed | **18 fail**, each SyntaxError before intended assertions;0 canceled,0 skipped,0 todo | Runner927.4459ms; tool wall1.5187s; full stdout observed; identities below |
| `node --test test/javascript/web_push_controller_test.mjs` (focused reproduction, not replacement baseline) | Same | **1** | **18 tests,0 pass**; assertions not exposed | **18 fail**, same SyntaxError;0 canceled/skipped/todo | Runner355.9799ms; tool wall0.7820s; all failures reproduced |
| `bin/rails test` | Not executed | — | Unknown | Unknown | BLOCKED: Ruby/Bundler/service/verified isolated DB unavailable |
| `DISABLE_PARALLELIZATION=true bin/rails test:system` | Not executed | — | Unknown | Unknown | BLOCKED: above + browser/Selenium/assets unavailable |
| `RAILS_ENV=test bundle exec rspec` | Not executed | — | Unknown | Unknown | BLOCKED: Rails/doc-spec environment unavailable |
| Encryption-targeted Rails pass | Not executed | — | Unknown | Unknown | BLOCKED; no disposable DB/keys environment prepared |
| RuboCop, ERB lint, Biome, Brakeman, bundler-audit/importmap audit | Not executed | — | Not applicable | Unknown | No implementation or provisioned Ruby toolchain; CI evidence unavailable |
| Backup E2E, mobile Flutter, desktop Rust, Helm/chart scopes, live LLM evaluations | Not executed | — | Unknown | Unknown | Outside scoped web baseline here; report omission, no repository-wide PASS; live LLM runs not authorized |

## Every observed failing test

All in `test/javascript/web_push_controller_test.mjs`; all fail with `SyntaxError: Cannot use import statement outside a module` at VM evaluation of the initial Stimulus import. Line numbers identify the test declaration; parameterized cases share a line.

| Line | Exact failing identity |
| --- | --- |
| 76 | a rotated endpoint cannot test or disable an unrelated server registration |
| 88 | the local endpoint matches its own record rather than the newest session record |
| 101 | native browser failures display localized guidance without raw exception details |
| 107 | enable replaces an old VAPID subscription when its server registration is gone |
| 116 | a registered endpoint with an old VAPID key is not advertised as enabled |
| 129 | enable reuses a browser subscription already bound to the current VAPID key |
| 137 | failed old-key unsubscription does not register or report a working replacement |
| 152 | disable invalidates a poll already awaiting a provider result |
| 165 | a new failed Test cancels the earlier timer and ignores its in-flight result |
| 184 | disconnect invalidates late poll errors |
| 196 | a superseded poll 404 cannot remove a replacement registration |
| 212 | reconnecting the same controller does not revive a previous connection's poll |
| 226 | a Test POST completing with 202 after reconnect cannot change the new lifecycle |
| 226 | a Test POST completing with 404 after reconnect cannot change the new lifecycle |
| 248 | an old enable continuation cannot overwrite a reconnected controller |
| 248 | an old disable continuation cannot overwrite a reconnected controller |
| 269 | an old connect result cannot overwrite a new connection |
| 269 | an old connect error cannot overwrite a new connection |

`git ls-files --eol` reports `i/lf w/crlf` for both this test file and `app/javascript/controllers/web_push_controller.js`. The test removes imports using `/^import .*;\n/m`; the worktree source has CRLF. This directly explains an import remaining before `vm.runInContext` and is strong environment-specific cause evidence. It does **not** prove intended browser assertions pass in Linux/LF. No line-ending conversion, legacy test edit, narrowed baseline glob or dependency change was attempted. P3 should rerun the unchanged full Node suite in agreed Linux/LF baseline environment; preserve both attempts and investigate any failures there. No known-failure exception is approved.

A read-only in-memory diagnostic confirmed `{crlf:true, legacyImportRegexMatches:false, importRemains:true}` (exit0). Initial `node -e` invocation failed due Windows shell quoting before that diagnostic ran; retry via stdin succeeded. Neither diagnostic executed a test or changed a source/test file; neither supersedes the two failed test runs.

## Missing historical evidence / current counts

AS-IS `TESTING_BASELINE.md` and recon manifest explicitly report no tests executed. Regression Guard's historical323-pass statement has no local attached execution log/TESTING_DISCOVERY.md. Treat it as supplied context, not current or independently verified PASS. Current inventory counted1,409 Rails test files (94 system included),36 API documentation spec files,15 Node files. These counts agree with skill context but prove neither execution nor coverage.

New feature tests/TDD evidence: none, as required for planning. Baseline failures predate feature changes. No newly introduced failures are established because no feature implementation occurred; Rails state remains unknown. No legacy tests/fixtures were edited, skipped, deleted or weakened. No CI run URL, status/check result, protected-branch enforcement or exact merge candidate evidence is available. Existing PR workflow has manual dispatch and calls reusable CI; no dispatch/PR/push was performed.

## Required completion by P3 (after environment approval/readiness)

Confirm team base; record source status, actual Ruby/Bundler/Node/browser/service versions, flags/timezone, redacted resolved DB/Redis targets, parallel worker targets and credential isolation. Use already provisioned fresh disposable test stack or equivalent exact-SHA CI. No demo dataset, live providers or shared DB. Setup is a separate explicit environment task: **do not** treat this command reference as authorization to seed/load/reset/migrate.

Run all commands in [13](13_TEST_REGRESSION_PLAN.md) separately and retain raw logs outside application source, redacted. Report command, start/end/duration, exit, test/assertion/failure/error/skip counts, seed and artifacts. Diagnose failures with original seed/serial run; retry does not erase initial result. Do not change legacy assertions/helpers/runner to establish green. Team must approve any reproduced known-failure exception explicitly, otherwise full gate remains blocked. Append evidence rather than overwrite this failed Windows attempt.

Final status: **BLOCKED** for shared full baseline; observed Node scope **FAIL** (reproduced pre-existing checkout/harness failures). No PASS or harmless/flaky classification. Merge readiness: **NO**. Planning deliverables can be reviewed while baseline completion remains a mandatory prerequisite.

Planning preservation audit: all27 collected source-input/skill/pre-existing CSS SHA-256 fingerprints matched after generation; tracked feature-sensitive diffs and staged diff remained empty; HEAD/branch unchanged.16 new planning Markdown files only. No baseline exception, framework change, test modification or feature implementation was authorized or performed.
