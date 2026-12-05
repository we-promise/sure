# 02 — Baseline identity, drift and source verification

Date: 2026-12-05, Asia/Hebron. Static verification, except the Node commands in [baseline evidence](REGRESSION_BASELINE.md).

## Identity and preservation

- Discovery reference: branch `main`, `fc05655241c5e77784a5c0d7409d58169d0cde19`.
- Current branch / HEAD: `main` / the same SHA; `git log <reference>..HEAD` empty. Commit is available. **Team approval of this shared baseline is pending.**
- Starting status: ` M app/assets/tailwind/sure-design-system/_generated.css`, untracked `.agents/` and `docs/zakat/`. CSS was already marked modified; content diff/stat/raw against HEAD were empty with an LF/CRLF warning. Preserve the status and bytes; do not normalize or regenerate it.
- No staged changes were reported. Existing docs/skills are untracked, so a clean `git diff` alone cannot protect them. SHA-256 fingerprints were collected for all 24 supplied Zakat inputs, two requested installed skill files and the pre-existing CSS file before document generation.
- Old discovery status mentions `skills-lock.json`; current untracked inventory does not. No removal by this task is implied. No checkout/reset/branch/commit/push occurred.

## Verified findings (not a new discovery phase)

| Finding | Current source evidence | Implication |
| --- | --- | --- |
| Authenticated effective user and family | [Current:7](../../../app/models/current.rb#L7), [Authentication:24](../../../app/controllers/concerns/authentication.rb#L24), [User:231](../../../app/models/user.rb#L231) | Use `Current.user`, including impersonation; derive tenant and accessible relation before child reads |
| Access, writes and finance inclusion differ | [Account:121](../../../app/models/account.rb#L121), [158](../../../app/models/account.rb#L158), [180](../../../app/models/account.rb#L180) | No family-wide or finance-report shortcut; beneficial ownership is additional metadata |
| Dated generated closing components | [Balance:9](../../../app/models/balance.rb#L9), [schema:251](../../../db/schema.rb#L251) | Read `end_cash_balance` / `end_non_cash_balance` at exact date/native currency, not opening fields or current Account balance |
| Materializer writes holdings before balances under account lock | [Materializer:16](../../../app/models/balance/materializer.rb#L16) | Zakat must not call it on GET or create a competing ledger |
| Manual forward / linked reverse and overrides | [Account::Syncer:8](../../../app/models/account/syncer.rb#L8), [42](../../../app/models/account/syncer.rb#L42), [ReverseCalculator:2](../../../app/models/balance/reverse_calculator.rb#L2) | Backdated update tests must respect provider anchor behavior |
| Unknown FX can contaminate native balances | [SyncCache:63](../../../app/models/balance/sync_cache.rb#L63), [94](../../../app/models/balance/sync_cache.rb#L94) | Holding conversion can use parity; entry conversion can drop rows. Final reporting FX validation alone is insufficient |
| Stored FX has no reliable provider column | [schema:823](../../../db/schema.rb#L823) | Provenance may truthfully be stored row/pair/date only; never fabricate a vendor |
| Current portfolio snapshot is not an arbitrary as-of API | [PortfolioSnapshot:12](../../../app/models/holding/portfolio_snapshot.rb#L12), [effective dates:25](../../../app/models/holding/portfolio_snapshot.rb#L25) | Require dated component evidence and anchor agreement; otherwise review |
| Source writes already queue sync | [Transactions:125](../../../app/controllers/transactions_controller.rb#L125), [179](../../../app/controllers/transactions_controller.rb#L179), [EntryableResource:33](../../../app/controllers/concerns/entryable_resource.rb#L33), [Entry:513](../../../app/models/entry.rb#L513), [Import:290](../../../app/models/import.rb#L290) | Re-read after existing jobs; no new finance callbacks/hooks |
| Privacy-preserving page refresh exists | [Account event:10](../../../app/models/account/sync_complete_event.rb#L10), [Family event:8](../../../app/models/family/sync_complete_event.rb#L8), [shared subscription:22](../../../app/views/layouts/shared/_htmldoc.html.erb#L22), [sync toast](../../../app/javascript/controllers/sync_toast_controller.js) | Broadcast generic sync notice only; authenticated request recalculates each user's output |
| Family timezone used in web and sync | [Localize:114](../../../app/controllers/concerns/localize.rb#L114), [Family:855](../../../app/models/family.rb#L855) | Inject resolved date/timezone into adapter/engine; no UTC-day guessing |
| New controllers inherit side effects unless scoped out | [AutoSync](../../../app/controllers/concerns/auto_sync.rb), [WebUsageTracking](../../../app/controllers/concerns/web_usage_tracking.rb) | New Zakat base must suppress its own inherited sync/usage callbacks; do not modify shared concerns |
| Sensitive-input log filters are not generic finance redaction | [filter initializer:6](../../../config/initializers/filter_parameter_logging.rb#L6) | SEC-01 is an explicit proposed scope exception, not silently safe logging |
| Same declared test inventory | 1,409 Rails `*_test.rb`, including 94 system; 36 API docs specs; 15 Node files, counted with `rg --files` | File counts are not runtime pass counts |

## Documentation qualifications rechecked

| ID | Verification | Disposition |
| --- | --- | --- |
| D-01 | [ScopedTransactionsQuery:18](../../../app/models/income_statement/scoped_transactions_query.rb#L18) uses `@family.investment_contributions_as_spending?`: expense vs investment. Loan payments remain expenses | Confirmed; architectural prose is too categorical; preserve source semantics |
| D-02 | [Transaction:191](../../../app/models/transaction.rb#L191) defines `BUDGET_EXCLUDED_KINDS = funds_movement one_time cc_payment`; transfer and uncategorized lists differ | Confirmed; report exclusions cannot become religious exclusions |
| D-03 | [Ai::Transport](../../../app/models/ai/transport.rb), [Assistant::Provided:4](../../../app/models/assistant/provided.rb#L4) retain separate routed transport and legacy registry lookup | Confirmed; no Zakat addition to either surface |

AS-IS source links/line bounds were checked separately from semantic sampling; see inventory audit note. No upstream documentation corrections are included. Source identity matching discovery does not establish environment identity: Windows CRLF and missing runtime services materially affect the baseline. No existing functionality is declared verified by execution of Rails in this pass.
