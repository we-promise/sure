# R09 — Security architecture

Status: mandatory design controls for implementation, not a security certification. No runtime security controls are added by this document.

## 1. Security goals and scope

Protect confidentiality of financial balances, religious preferences, ownership evidence, assessment results and source credentials; integrity of rules, valuations, dates, ownership and computed outputs; availability of Sure and the zakat feature. Minimize stored and transmitted data. Deny by default. Scope is a personal assessment inside one authenticated Sure family, not a household-wide calculation or payment service.

Existing integration points inspected: [ApplicationController](https://github.com/danasamaro/sure/blob/feat/zakat/app/controllers/application_controller.rb) includes authentication, Pundit and account authorization; [Current](https://github.com/danasamaro/sure/blob/feat/zakat/app/models/current.rb) distinguishes actual and impersonated users; [Account](https://github.com/danasamaro/sure/blob/feat/zakat/app/models/account.rb) exposes access via ownership/share; [User](https://github.com/danasamaro/sure/blob/feat/zakat/app/models/user.rb) uses password support and conditional encryption for certain fields. Existing controls do not automatically protect new controllers, jobs or records. Verify the local authentication concern, policies, sessions, encryption config and CSRF behavior at R11/R21. Never expose config or credentials in diagnostics.

## 2. Authentication and authorization

Use existing Sure session authentication for browser endpoints. Do not build a parallel login system. Require active authenticated user and family membership; deny unauthenticated access, including background endpoints. Use `Current.user` with explicit authentication and compare `Current.true_user` for impersonation; block zakat operations in impersonation/support sessions in MVP. No public API in initial scope; later API endpoints require explicit scoped authentication and independent authorization. Guest writes are denied. Preserve existing CSRF protection and session expiry/rotation; do not add skips for convenience.

| Operation | Allowed actor / decision |
| --- | --- |
| Read own settings/assessment | Active subject; same family and personal profile; recheck every referenced account and derived result's access. |
| Update own preferences | Active non-guest subject; permitted school/currency/policy fields only; optimistic locking. |
| Submit ownership evidence | Subject with current account access; own claim only; evidence remains unconfirmed until authorized confirmation. |
| Confirm ownership | Explicit verification workflow and write-authorized account access; no confirmation from read-only share; unresolved until team approves workflow. |
| View another user's result | Denied in MVP, including family admin and support impersonator. |
| Approve rules/market sources | Separate trusted maintainer process, not ordinary family admin or end-user request. |
| Recalculate in background | Internal worker with server-created subject and generation; reload active user and scoped account permissions, no ambient Current context. |
| Delete/export personal evidence | Subject or existing authorized privacy workflow; scope and recheck all dependencies. |

Suggested enforcement in `Zakat` policies, controllers, query adapters and writers. Never trust `family_id`, `user_id`, ownership fraction, attributed balance, FX rate, source approval, rule status, due amount or calculation state from the browser as authoritative. A user-supplied ownership claim is validated and persisted as a claim, not trusted calculation evidence. Load profiles through authenticated user+family; for account references use an authorized relation intersected with the same family. Never `Account.find(params[:id])` followed only by an incidental family check. Do not use family-wide access as a fallback when Current user is absent. Return generic 404/403 without existence leaks. Composite FKs described in R08 add integrity, not a substitute for record-level policies.

Access revocation is immediately effective at reads and writes, including historical assessments, cached results, exports and job publication. Invalidate dependent totals when scope changes; if any relevant referenced account is no longer authorized, withhold the old aggregate and details, rather than merely hiding its item. Check access before materialization and again before storing/publishing under the generation/locking protocol. Do not include other users' private shares, full account balances or raw evidence in personal output unless independently required and authorized; default to attributed amounts.

## 3. Data and calculation integrity

All financial calculations happen server-side. Allowlist school/version, currency registry codes, supported policy and normalized kind; validate dates and bounded range, ownership evidence, positive finite FX and thresholds, decimal precision and completeness. Parameterized ActiveRecord queries; no string interpolation of SQL or dynamic `constantize` of user input. Strong parameters only permit editable settings or claim inputs; reject unexpected nested attributes and validate JSON shape/size. Use BigDecimal and approved rounding, distinct known zero vs missing; no implicit currency, historical fallback or unsupported ruling. Verify approved rule artifact digest and source versions; do not let users supply arbitrary rule/URL or amount overrides for confirmed assessments. Store source/date/direction/rate/provenance and immutable rule/input snapshots; absence of required evidence produces incomplete status. Provider provenance marked unverified must not be represented as verified. Never overwrite a prior completed calculation when inputs change; generation mismatch invalidates current status.

Use DB transactions for ownership, assessment items and totals; lock profile for revision/idempotency, lock account for ownership invariants (consistent ordering when multiple). Cross-row ownership allocation checks protect against concurrent claims. Use DB constraints and safe foreign keys from R08. Write audit metadata for preference/ownership/rule changes, assessment creation/invalidation, denied access and source approval as appropriate; no raw private facts. Restrict audit mutation and access; alerts for repeated denials and data integrity violations.

## 4. External sources and trust

Treat provider data as untrusted until validated. Use fixed configured allowlists of HTTPS host/path/ports and provider IDs; no user-supplied URLs, no arbitrary redirects. Block loopback, link-local, private/internal addresses and metadata endpoints; validate DNS and actual destination against SSRF/rebinding, enforce egress restrictions where possible. Disable redirects or revalidate each hop, enforce TLS certificate validation and timeouts, cap response sizes, validate schema/content type, dates, units, currency, positive finite values and source identity. Provider credentials stored in Rails credentials or deployment secrets; rotate, least privilege, redact from logs. No personal financial data in market-data requests. Source ingestion is separate from calculation, versioned and reviewed; avoid network inside DB transactions. Stale or missing verified quote yields incomplete assessment unless reviewed date policy explicitly permits a documented observation. Reject conflicting/unapproved corrections, preserve original evidence, trigger recalculation. Do not treat TLS alone as proof of religious validity or price accuracy.

## 5. Privacy and deployment controls

TLS for browser and provider transport in deployed environments; configure secure/HttpOnly/SameSite session cookies consistent with Sure, no token in URL. Restrict PostgreSQL/Redis to internal network and least-privilege service roles; encrypt backups/storage and configure ActiveRecord encryption where appropriate, protect keys separately. Local development is not a production-security guarantee. Disable public access to admin/job dashboards. Avoid returning financial data to third-party analytics, LLMs, external logging or providers. Keep only necessary personal evidence; see R08 retention/deletion policy. Use no real bank data in fixtures or screenshots.

Use Rails output escaping and safe templates; never mark provider/user text HTML-safe. CSRF token for state-changing browser requests, no GET mutations. Add `Cache-Control: private, no-store` on personal results, no shared CDN cache. Cache keys must include family, user, scope revision, date, policy and input generation; invalidate on revoke/change. Logs and monitoring use reason codes, correlation IDs and aggregate timings, not amounts, bank account identifiers, religious preferences, tokens, credentials, ownership details or raw provider bodies. Restrict logs and enforce retention. Redact exceptions and return generic user-facing errors.

## 6. Availability and asynchronous work

Rate-limit per authenticated subject/family and IP where suitable, cap input count and date range, paginate historical reads and bound concurrency. Suggested initial limit for interactive assessment requests: 10/min per user and one active computation per profile, tune after testing; historical processing uses bounded batches. Coalesce redundant jobs, bound retries and apply backoff, use dead-letter/failed-job monitoring. Redis job payloads hold minimal opaque IDs/generation only, not balances, secrets or ownership details. Recheck active user, scope and generation in worker; discard superseded jobs. Clear/reset request context in workers; do not assume Current is set. No long locks during network I/O. Failed computation never publishes a fabricated zero or overwrites valid history.

## 7. Implementation gates and security acceptance tests

| Gate | Required evidence before release |
| --- | --- |
| Authentication | Anonymous, inactive and impersonated requests denied; guest writes denied. |
| Object authorization | Two families and two users in same family; ID tampering, list/show/export/job paths; read-only share cannot confirm claim; admins cannot view personal results. |
| Revocation | Previously allowed account access revoked mid-job; cached/old aggregate and items withheld; job cannot publish. |
| Integrity | Tampered due, FX, ownership, family or rule fields rejected/ignored; exact decimal inputs; missing data incomplete; concurrent over-allocation and duplicate job tests. |
| Web | CSRF rejection, XSS output escaped, parameterized queries and strong parameter tests. |
| Providers | SSRF blocked, redirect/private address rejected, malformed/oversized response and invalid quote rejected; no secrets leaked. |
| Privacy | Logs/caches/Redis payload inspection with synthetic data; no financial details in shared cache; deletion/export and backup policy tested. |
| Availability | Rate-limit, bounded date range, retry and idempotency/load tests; no impact to original Sure reports. |

R09 documents controls; R11 and R21 implement them, R23 tests the backend, R31 performs independent final security review. No test is marked passed without executing it. Unapproved ownership verification, retention, source access and production encryption/egress settings remain release gates.
