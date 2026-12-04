# R06 — Ownership & User Preferences

The assessment subject is one authenticated user within one family. Sure's `Account.accessible_by` grants access through `owner_id` or `AccountShare`. `included_in_finances_for` also uses the share's `include_in_finances` flag. Those fields govern application access and financial presentation. R06 needs dated evidence of economic ownership for each cash amount. See [Account](../../app/models/account.rb) and [AccountShare](../../app/models/account_share.rb).

## Ownership requirements

| Case | Required behavior |
| --- | --- |
| Confirmed whole ownership | The authorized snapshot supplies fraction 1 or the attributed amount on the assessment date |
| Confirmed partial ownership | Use the effective fraction from 0 through 1 inclusive, or an amount already attributed to the user. The same share is applied once |
| Access via share, or legacy account without confirmed ownership | Unknown share with an explicit unresolved reason. No automatic equal split or inference from permissions |
| Explicit zero ownership | Preserve the known zero for the assessment; a missing share remains unknown |
| Share changes over time | Resolve the effective assignment at each date. Missing or conflicting date coverage stays unresolved |
| Conflicting attribution inputs | The snapshot builder must reject or flag inconsistent source facts. Downstream R05 uses a supplied attributed amount once |

A prospective ownership record needs the family, account and user identifiers, effective start and optional end, decimal fraction or supported amount evidence, source and audit metadata. Define effective ranges consistently, prevent overlapping active versions for the same participant, and enforce that confirmed fractions across participants never exceed one over the same interval. An incomplete remainder stays unassigned. R08 chooses storage and transactional constraints. R09 reviews who can confirm changes and how disputes and imported evidence are handled.

Reads and writes must bind the actor to the current family and existing account authorization before checking domain permissions. Snapshot readers must never emit other participants' private records or the original full balance in a user's result unless the requesting actor has an independent need and permission. Account access revocation triggers authorization rechecking and invalidates affected cached results. Historical edits need to trigger recalculation only for the affected users and dates after commit.

## User preferences

| Input | Required behavior |
| --- | --- |
| Madhhab | Explicit per-user selection of `hanafi`, `shafii`, `maliki` or `hanbali`. Unknown or unset remains unresolved |
| Assessment currency | Explicit per-user supported currency code, validated with Sure's currency registry. The family currency may be offered as an initial suggestion |
| Nisab policy | Resolve through R04 and retain the effective policy version used in each assessment. Review which policy choices are offered before exposing a preference |

Use `User#with_locked_preferences` if R08 selects the existing preferences JSONB for current selections. Store a snapshot of the effective selections with each assessment so edits do not rewrite historical results. Restrict edits to the authenticated user or a separately authorized workflow. Avoid settings, migrations or UI changes until the architecture and contract decisions are made.

Acceptance requires two users with the same account visibility but different confirmed shares to receive distinct personal results, unrelated families to receive no account data, revocation to invalidate visibility, dated share changes to preserve history, and concurrent edits to retain both ownership consistency and unrelated preferences. See the [R05 snapshot examples](asset_classification.md).