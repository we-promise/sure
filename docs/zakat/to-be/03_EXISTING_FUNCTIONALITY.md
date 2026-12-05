# 03 — Existing functionality to preserve

This is a preservation contract for the proposed feature, grounded in [02 source checks](02_BASELINE_DRIFT.md) and the AS-IS reports. No finance behavior changes are proposed.

| Existing workflow / value | Current semantics | Zakat boundary and regression set |
| --- | --- | --- |
| Accounts and shares | Family accounts with optional user owner and explicit share permissions; report inclusion separately controlled | Read authorized accounts, confirm beneficial share separately; G-A in [13](13_TEST_REGRESSION_PLAN.md) |
| Ledger and balances | Entries delegate Transaction/Trade/Valuation. Negative transaction amounts are inflows, positive outflows; valuation is absolute. Liability flow direction differs | Consume generated dated closing amounts; do not sum income/expenses into a second ledger; G-B |
| Scheduled, pending and split entries | Balance sync excludes future, pending and split parents; scheduled projections are separate | No future wealth or split-parent duplication; preserve existing entry helpers; G-B/G-C |
| Manual accounts | Forward calculation from anchors and valuations; incremental windows preserve earlier history | Historical changes reflect after native sync, subject to valuation resets; G-B/G-C |
| Linked accounts | Reverse calculation from current provider anchor; provider overrides and holdings dates may differ | Do not promise a backdated expense always changes today's anchored balance; assess correct historical date and show gaps; G-B/G-I |
| Transfers | Pairs in same family; signs, currencies, date tolerances and destination classifications govern matching | Movement is not a second asset or automatic new Hawl; unmatched timing/ownership requires review; G-C |
| FX | Different helpers use exact/recent/provider/stored or later fallback; missing entry/holding conversion can affect balance construction | Zakat stored-only bounded selection, evidence checks and explicit rate; leave legacy paths intact; G-F |
| Investments | Account total includes cash + holdings; cost basis/returns/dividends/performance describe distinct values | Reliably dated cash only in P0; holdings visible as review unless enabled. No total+components or income duplication; G-I |
| Loans/cards | Principal calculations, amortization, statement summaries and due projections are distinct | User-confirmed approved eligible principal only; interest/paid/forecast amounts cannot silently qualify; G-D |
| Bills | Series, occurrences, matching and allocations describe schedules/payment state | Supporting evidence, never a new debt merely because a bill exists; G-D |
| Reports/budgets | Viewer finance scope, exclusions, one-time activity and family investment-contribution preference shape analytics | Not the Zakat base. Preserve income statements, rollover and net worth; G-R |
| Goals/plans | Account links, backing allocations, contributions and pledges refer to existing money | Goal savings remain potential owned cash; pledges/reservations are neither new assets nor payments; G-R |
| Transactions/import | Existing controller paths queue account sync; ImportJob publishes then family sync; destructive and idempotent workflows have existing contracts | Exercise real add/edit/delete/publish/job paths in new integration tests; never patch controllers to notify Zakat; G-C |
| Web/auth | ApplicationController uses session authentication, CSRF, localization, effective user and existing guest restrictions | New controllers inherit these boundaries; no API/SSO/session changes; G-A/G-U |
| Sync refresh | Existing shared family stream sends generic sync toast; browser re-fetches its own page | Reuse authenticated refresh and explicit Refresh action. No user-specific financial payload in shared broadcasts; G-U |
| AI/MCP | Shared function registry can expose tools on both surfaces | No registration, assistant function, AI route, prompt, trace, telemetry or provider change; preservation audit |

Source reads and user-owned Zakat metadata must not change balances, entries, transfer links, goals, budgets, loans, reports, providers or authorization. New preservation tests compare serialized source rows/counts/timestamps and finance outputs immediately before/after Zakat GET and metadata writes. Native finance edits and jobs in integration tests intentionally mutate finance fixtures; compare Zakat reads only after those operations finish. Do not assert finance never changes while testing a real financial edit.

Account access today is a security prerequisite even for old assessment dates; historical ownership confirmation cannot restore revoked access. Disabled historical accounts require date/lifecycle evidence, while draft or pending-deletion data is reviewed rather than silently trusted. Closed/deleted accounts and missing historical records are completeness gaps, not evidence that wealth was depleted.
