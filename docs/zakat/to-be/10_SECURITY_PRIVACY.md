# 10 — Security, privacy and test isolation

Proposal subject to A-01/A-06/A-08/A-10 and SEC-01 approval. Financial access and religious attribution are separate checks; neither family membership nor app admin status confers another user's private Zakat profile.

## Authorization sequence

1. New `Zakat::BaseController < ApplicationController` retains session authentication, CSRF, localization, effective impersonated identity and existing security concerns. Use `Current.user` / `Current.family`; reject missing user, do not use Current's nil-user family fallback. Proposed preview gate uses **per-user** helper; preview is not authorization.
2. Derive profile via `Zakat::Profile.where(user: Current.user)`, never by arbitrary profile/user/family ID. Metadata writer independently accepts effective user and scopes every lookup; a controller check alone is insufficient.
3. Start finance reads at `Current.user.accessible_accounts` (family-scoped), intersect child account IDs, and scope nested account/component/date/debt IDs before all display/write. Account share `read_only` may allow reading source and saving one's own private Zakat annotation if approved; it never permits modifying source data. Guest writes remain denied using existing non-guest restriction.
4. Beneficial ownership, percentage, legal capacity and purpose are explicit dated facts. Visible shared account without confirmed ownership is review; third-party ownership excluded only with confirmation. No other family member's Zakat profile/confirmations contribute to an individual's assessment.
5. Recheck current access on every request and immediately before rendering results, including historical dates and failed validation rerenders. Saved metadata rows do not grant finance access. Private/revoked IDs receive uniform scoped not-found; errors/warnings must not reveal names, existence, amounts or provider messages. No cross-user aggregate cache in P0.

## Inherited callbacks and outbound boundary

Current [AutoSync](../../../app/controllers/concerns/auto_sync.rb#L1) registers `before_action :sync_family` and can enqueue provider refreshes and family sync on an eligible ordinary request. New Zakat base proposes `skip_before_action :sync_family` **only for its own new controllers**. This preserves existing pages' auto-sync and prevents a calculation from initiating finance writes/provider work. Test with auto-sync otherwise eligible and assert no finance jobs/refresh requests from Zakat GET or metadata writes. Existing source change/sync workflows still run independently.

Current [WebUsageTracking](../../../app/controllers/concerns/web_usage_tracking.rb#L1) registers a generic daily usage after-action; proposed new base also suppresses `capture_daily_web_usage` on new Zakat routes to keep the feature from triggering new usage capture. No global concern or telemetry configuration edits. Inherited auth/Sentry/Redis/infrastructure remain; “pure engine/no provider work” does not claim the entire Rails request has no infrastructure connections. No new Zakat payload may enter tracing, analytics or exception context; audit shared layout integrations and sanitized request logs in verification.

No assistant function/registry entry, MCP tool, AI route/transport/client, outbound prompt, usage row or provider is introduced. UI does not serialize assessment inputs to global JS, share streams, data attributes, public API or browser storage. Native family stream carries only existing generic sync notice; each user gets a fresh authenticated request. Reuse privacy-sensitive amount classes, native escaping and localized messages. No raw HTML from quote/evidence labels; no attachment download/provider scraping.

## SEC-01 — input redaction is not already solved

[Existing parameter filter](../../../config/initializers/filter_parameter_logging.rb#L6) filters credentials and some provider bodies, **not arbitrary Zakat confirmation/debt/quote fields**. A controller before_action is too late to assume request-start logging is safe. Do not claim request-log privacy from “we add no log calls.”

Recommended explicit exception: P3 adds only `:zakat` to `config/initializers/filter_parameter_logging.rb`; all new write forms use one top-level `zakat` envelope and strong parameters. Query strings contain only nonsecret date/tab/locale, never ownership/debt/amounts. Test actual filtered request/log/error representations using a synthetic sentinel; no reliance on reading source text or on a mock logger alone. Confirm exception tracing uses filtered parameters and contains no result snapshot. This is a fourth existing-file edit **outside the three-path allowlist**: not authorized by NFR-03 or this document. Require a separately recorded team scope amendment. If rejected, implement an approved equally effective pre-logging redaction mechanism and revise exact ownership; do not ship sensitive metadata writes with unverified logging. No redaction edit was made now.

## History, revocation and deletion

P0 stores only user-owned dated confirmations, not source balances/names or confirmed obligations. Exact-date corrections increment revision and change live estimates with a visible warning that obligation/payment history is not tracked. No paid=0 default, ordinary charity inference or automatic ledger payment. A-06 must approve inaccessible retention of annotations after share revocation; retrieval always requires current access. Account FK cascade removes associated metadata on account deletion; user/profile cascade removes all personal feature data without restricting legacy deletion. No orphaned financial payload or public exports.

P1 history/payment support is deferred. Before enabling it approve immutable input/rule revisions, correction workflow, deletion/retention, source revocation redaction of detail **and totals**, intention/payment allocation and reconciliation after source edits/deletions. A preserved total can leak revoked account values even if the row label is hidden; suppress/restrict whole affected result until privacy policy allows a safe representation.

## Required security verification

New tests cover unauthenticated access; guest mutation; per-user preview; same-family unshared, cross-family, read-only/full-control sharing, explicit third-party and joint ownership; forged profile/account/component/debt IDs; stale revision; revoked access after save and before render; disabled/deleted sources; admin/impersonation effective identity; CSRF-preserving routes; log sentinels; no provider/AI/usage calls and no private broadcast payload. Compare source financial rows and outputs around Zakat reads/writes. Existing auth/share/API/session tests remain unchanged and rerun.

## Baseline and implementation isolation

P3 owns one disposable test environment and logs. Verify effective RAILS_ENV **and resolved connection configuration**: `POSTGRES_DB` and DATABASE_URL can override names; do not trust `sure_test` text. Record redacted host/database/user role and Redis endpoint/DB, use a role unable to reach live resources, no production mounts/credentials, no live provider/LLM evaluation. Separate partner DB names, parallel worker DBs, Redis DBs, Selenium and app ports; worktrees alone are insufficient. Existing .env contents/secrets are not read or printed. Current environment is unprovisioned; see [baseline](REGRESSION_BASELINE.md).
