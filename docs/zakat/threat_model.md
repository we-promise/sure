# R09 — Threat model

Status: design-stage STRIDE analysis. Risks describe potential attacks, not verified vulnerabilities in Sure. Residual risks remain open until implementation and tests.

## 1. Assets, actors and assumptions

Assets: personal finance facts, dated ownership claims, religious settings, results/explanations, historical source and policy evidence, session credentials, provider keys, audit data and availability. Actors: authenticated subject, another family member, read-only account share, family administrator, anonymous client, support impersonator, background worker, maintainer and external provider. Adversaries may be malicious insiders, compromised sessions or providers, or concurrent users. UUIDs are identifiers, not secrets. Trust in an authenticated actor does not imply trust in financial claims. MVP does not move money or provide public assessment APIs.

## 2. Trust boundaries and data flow

```mermaid
flowchart LR
  subgraph B1[Untrusted client boundary]
    U[Browser or client]
  end
  subgraph B2[Application trust boundary]
    R[Rails authentication and policies]
    Z[Zakat orchestration and strategies]
    W[Background workers]
  end
  subgraph B3[Restricted storage boundary]
    P[(PostgreSQL)]
    Q[(Redis jobs and cache)]
  end
  subgraph B4[External source boundary]
    X[Approved FX and nisab sources]
  end
  U -->|TLS, session, untrusted inputs| R
  R -->|Scoped subject and validated input| Z
  Z -->|Scoped queries and transactions| P
  Z -->|Opaque IDs and revision| Q
  Q --> W
  W -->|Reload authorization| Z
  W -->|Allowlisted HTTPS, no private facts| X
  X -->|Untrusted observations| W
  W -->|Validated versioned evidence| P
  R -->|Authorized personal response| U
```

B1: browser inputs untrusted; authentication, CSRF, authorization, validation and output escaping at Rails. B2: enforce actor/subject/tenant between controllers, jobs and domain services; no bypass for internal callers. B3: DB role, tenant constraints, transactional updates, network isolation; Redis is not authoritative and must not carry private values. B4: authenticate endpoint, constrain egress, validate provider response and provenance; never send personal financial facts. Maintainer/secret/backup operational access forms an additional privileged boundary; enforce least privilege, approval, logging and key rotation.

## 3. Risk register

STRIDE: S spoofing, T tampering, R repudiation, I information disclosure, D denial of service, E elevation of privilege. Initial severity is qualitative: Critical = cross-tenant/private exposure or materially corrupted confirmed result; High = substantial loss of confidentiality/integrity/availability; Medium = bounded exposure or operational impact. Priorities are design judgments, not measured probabilities. All statuses are Open until verified.

| ID | STRIDE | Scenario | Initial risk | Planned mitigation | Required verification / residual concern |
| --- | --- | --- | --- | --- | --- |
| T01 | S/E | Anonymous, inactive or impersonated actor invokes personal endpoint | Critical | Sure session auth, active user, deny impersonation and missing context | Anonymous/inactive/support tests; stolen valid session remains a risk |
| T02 | I/E | Change profile/account/result ID to read another family | Critical | Scoped policy and relation, composite FKs, generic error | Cross-family read/write/list/export/job tests |
| T03 | I/E | Same-family admin or shared user reads another subject's assessment | Critical | Personal subject policy, account access and economic ownership separate | Two-user same-family tests, admin/guest/share roles |
| T04 | T/E | Client injects due amount, rule version, ownership or family | Critical | Strong parameters, server computation and verified claims, fixed registry | Tampered nested and hidden fields; no fallback to client totals |
| T05 | T | Concurrent ownership claims exceed total share or overlap | Critical | Account lock, interval exclusion, cross-row allocation validation | Concurrent test: only valid allocation commits; lock ordering |
| T06 | T | Missing FX/balance/nisab treated as zero or guessed | High | Explicit completeness, positive finite validation, no unapproved fallback | Unknown vs zero, exact-date tests; source availability still limits result |
| T07 | T/I | Malicious external quote, unit, stale date or correction | High | Approved policy/source, validated units/date, immutable provenance | Invalid/missing quote and correction replay; provider trust remains conditional |
| T08 | I/E | SSRF through provider URL, redirect or DNS rebinding | Critical | Static HTTPS allowlist, IP/egress controls, redirects disabled/revalidated | Private/link-local/redirect/oversize tests; deployment egress review |
| T09 | T/I | SQL injection through filter/date/ID | Critical | Parameterized ORM queries, allowlisted sorting, bounded input | Injection regression tests and code review |
| T10 | I/E | XSS through account labels, provider errors or explanations | High | Escaping, safe templates, no raw HTML | Script payload rendered as text, no script execution |
| T11 | S/T | CSRF changes settings or ownership claim | High | Existing CSRF checks, no GET mutations, secure cookies | Cross-origin tokenless requests denied |
| T12 | I | Logs, Redis, cache, exports or backups leak financial/religious data | Critical | Minimal payloads, redaction, no-store, tenant/subject cache keys, restricted storage | Synthetic log/cache/export inspection and backup review |
| T13 | T/I | Job runs after revoke or uses stale inputs | Critical | Reauthorize, check generation under lock, withhold stale aggregate | Revoke mid-job; race and retry tests |
| T14 | D | Unbounded history, duplicate jobs or oversized provider responses | High | Limits, pagination, timeouts, dedupe, capped retries | Load, timeout, queue failure and rate-limit tests |
| T15 | I/E | Provider credentials or database secret committed/exposed | Critical | Secret management, scoped roles, rotation, redaction | Secret scan, config review; no real keys in tests |
| T16 | T/R | Rule or source evidence changed without accountable approval | High | Reviewed immutable version/digest, append-only audit and snapshots | Version/digest mismatch, correction and audit permission tests |
| T17 | T | Float rounding or conversion direction changes confirmed due | High | BigDecimal, directed exact-date FX, recorded rounding policy | Boundary/precision/identity/missing rate tests |
| T18 | I/R | Account or user deletion leaves private historical evidence accessible | Critical | Immediate deny, coordinated purge of derived data/cache/jobs/backups policy | Deletion/revocation/export tests; backup expiry verified |
| T19 | T/D | Concurrent writes/partial failure create duplicate or inconsistent assessment | High | Atomic transaction, profile lock, unique idempotency key, bounded retries | Rollback/failure/retry and concurrent revision tests |
| T20 | T/R | User falsely claims ownership or a disputed amount | High | Claim vs confirmation state, approved verifier/evidence, unresolved by default | Read-only share denial, conflicting/unknown evidence tests; self-report truth cannot be guaranteed |

## 4. Abuse cases and invariants

- A user with a legitimate session requests an unrelated account UUID: no object, existence detail, aggregate or log leak. Same rule for export and queued work.
- Two concurrent 0.75 ownership claims overlap: allocation cannot exceed 1.0; do not silently normalize to equal shares. Unconfirmed claims cannot enter assessment.
- Provider returns a non-finite, stale, malformed or corrected value: reject or process through reviewed policy; previous assessment remains traceable, no fabricated due amount.
- A worker starts before access is revoked: recheck at write/publish and read; discard obsolete generation, deny old affected aggregate.
- An attacker floods assessment requests or selects excessive history: reject/bound workload; existing Sure features remain responsive.

## 5. Release gates and ownership

R07 architecture supplies trusted component boundaries; R08 database supplies tenant keys, constraints and versioning; R10 finalizes input/output and error semantics. R11 implements foundation authorization/integrity, R21 implements full security, R23 covers regression tests, R31 reviews deployment and residual risk. Critical and High cases require evidence or explicit documented risk acceptance before real financial data is processed; no claim of security validation from design alone. The team must approve ownership verification, rule/source review, retention and deployment controls. Review this model whenever endpoints, new asset kinds, providers, admin privileges or payments are added.
