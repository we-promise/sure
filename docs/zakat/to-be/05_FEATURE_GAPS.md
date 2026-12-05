# 05 — Feature gaps, release proposal and blockers

**Candidate P0:** authenticated individual cash assessment; user-owned date-specific ownership/purpose/exclusions and approved debt inputs; approved Nisab/Hawl policy; exact dated data/FX; transparent supported-subset estimates and review states; personal/rental/operating asset classification; real historical recalculation after native sync. FR-01–09 are planned, not implemented or approved in full.

| Gap | Existing evidence | Proposed completion |
| --- | --- | --- |
| Religious eligibility / beneficial percentage | App owner/share is an access model | Explicit individual capacity/ownership confirmations, joint shares only under approved A-01 |
| Zakat method, threshold, calendar | No Zakat/Nisab/Hawl implementation identified by discovery | Pure approved policy pack; manual dated threshold quotes and user-confirmed lunar dates; A-02 blocks definitive output |
| Source quality proof | Dated components exist; failed/missing FX may affect them; provider observations may be older | Read-only quality reader, date/anchor/FX evidence. If proof unavailable use review, not invented reconstruction |
| Asset purpose / lawful portion | Account type and category insufficient | Exact-date Zakat annotations; no global `zakatable` column or core callback |
| Debt eligibility and historic principal | Loan/card/bill data have finance-specific meanings | Approved debt policy plus dated principal and dedup identity; unknown future/interest/settled amounts rejected/reviewed |
| Explainable output | Existing DS/formatters, no Zakat page | New controller/views, reason-code breakdown, no domain math in ERB |
| Refresh after real changes | Native entry/import jobs/materializer and generic sync toast exist | Fresh request with coherent evidence; pending/failed/stale/racing sync prevents definitive answer; no hook |
| Saved obligations/payments | No feature-owned assessment history | P0 live estimates explicitly do not track obligations or payments; payment status `not_tracked`, due amount null. Never imply earlier obligations disappeared |
| Executable regression baseline | Existing suites and CI; current Node run fails | Partner 3 alone completes/reports isolated Rails/browser/docs/encryption baseline; do not repair legacy tests |

## Scope boundary

- P0 numeric support is limited to lawful owned Depository cash and **reliably separable** investment cash, grouped once under approved monetary rules. If investment component quality cannot be established, its amount is unknown/review; complete personal assessment is withheld. Unknown material holdings cannot disappear behind a complete cash total.
- P0 classifies personal home/car, operating equipment and rental asset itself as excluded only with approved purpose evidence; retained rent is already cash. Resale intent, unreceived rent and uncertain purpose remain review.
- P0 debt support requires approved A-04 and credible dated principal. A confirmed absence of qualifying debts may be an input; absence of detected liability records is not proof of no debt.
- P1 FR-10: metals, trading shares, resale/trade inventory only after policies, data, extra ownership manifests and tests are approved. FR-11 chart/automatic Hawl, FR-12 immutable history/payment tracking, FR-13 off-platform assets are separate opt-ins.
- P2 FR-14: long-term shares, receivable classes, crypto, funds, pensions, bonds/sukuk, crops/livestock need distinct evidence and rules; initial UI explains review/unsupported. Never apply monetary 2.5% or cash Hawl to all categories.

## Blocking gates

1. Approve A-01–A-08 and A-10 concrete P0 choices, especially A-02/A-04/A-05. A school label is not a test oracle.
2. Approve candidate base SHA, resolve missing discovery skill requirement, approve typed contract, DB/lifecycle and exact file ownership.
3. Complete baseline in isolated environment. Current host lacks Ruby/Bundler, has no running Docker test containers; target DB/Redis/browser unverified. Existing Node failures are reproduced, unapproved exceptions. Full verification remains blocked.
4. Prove source quality and actual backdated add/edit/delete/import behavior in real native paths. If the proof fails, correct new Zakat code or show incomplete states; no core finance changes.
5. Resolve SEC-01 request-log protection before metadata writes can ship. Recommended narrow parameter-filter edit is outside original allowlist and needs a separate explicit scope amendment. New feature base must also suppress inherited AutoSync/daily usage on its own routes, with no changes to existing pages.

P0 may honestly ship supported-subset estimates with review information if the team approves that scope. It cannot be marketed as complete Hanafi support or a definitive obligation when required facts/policies are unresolved. No new implementation tasks start in this planning phase.
