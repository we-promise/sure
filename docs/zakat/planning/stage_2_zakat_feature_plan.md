# Sure — Stage 2 Zakat Feature Plan (Codex handoff)

## 1. Goal and source files

Build an additive, explainable Hanafi Zakat feature inside Sure, not a standalone calculator. Required: integrate financial data, explain rules and amounts, update after add/edit/delete/import including backdated records, preserve existing features/authorization, deliver code, migrations, tests and docs. Monthly breakdown is optional. Public fork + submission branch + five-minute live demo. Deadline Saturday 2026-12-05 10:00 Asia/Hebron; portal opens 08:00.

Read these inputs before implementation:
- `zakat_hanafi_en.md` — Hanafi research, not final approval of disputed policies.
- `stage_1_product_user_flow_zakat.md` — product flows, financial data risks and verification gaps.
- `# Partner 3 — Stage 1 Research Outp.txt` — local setup, financial model and sync findings.
- `zakat_hanafi_rules_for_codex.md` — numbered proposed rules and examples.
- Codebase Discovery and other skill output Markdown when available. Not provided at time of writing; exact paths, APIs and access/sync behavior must be discovered in the team's pinned fork. Read repo AGENTS.md/README/relevant docs; verify skill output against code, don't trust invented APIs.

## 2. Non-negotiable additive development guardrails (all Codex sessions)

- Work against the same pinned base commit; run existing relevant tests before changes, record commands/results and any pre-existing failures. Run full suite where feasible and report unrun checks honestly. Do not make baseline failures pass by changing legacy tests.
- Never modify/delete/skip/relax existing tests or fixtures to make Zakat pass. No changing existing financial behavior, models' public contracts, sync jobs, auth scopes, calculations, reporting, budget or import logic. No broad refactoring or dependency upgrades.
- New namespaced Zakat code, new tables/migrations, new tests/fixtures, new docs. Reuse discovered existing read APIs and money/FX/time/calendar utilities; no duplicate ledger, balance engine or provider. Do not add monkey patches, callbacks to old models or new core dependencies without explicit approval.
- Only minimal additive routes/sidebar/i18n and generated schema changes may touch existing files, with team review. Any other existing-file edit requires explicit approval and a reason. Do not change existing migrations or columns. Preserve rollback of new tables; no destructive migration. Use repository style and constraints.
- Existing data stays read-only to Zakat. New Zakat-only inputs must be linked to authorized sources where appropriate. No financial write side effects just to calculate. Do not run destructive commands, seed shared database, leak credentials, or commit private finance records. Use isolated dev/test DBs.
- Before completion review `git diff` against base, list changed existing files, confirm old tests unchanged, run focused and regression tests, report failures without hiding them. Commit small reviewed changes. Never push/merge to shared branch without team's workflow.

## 3. Before coding — freeze scope and policy

Timebox 25–40 minutes together. Team decisions, not Codex guesses:
- Approve fiat Nisab basis, weight convention and dated price source (manual dated input acceptable). Approve grouping and start/end Hawl rules; use user-confirmed lunar anniversary/continuity for P0 with visible uncertainty. Verify dated balances and FX.
- Approve debt treatment, essential-needs/ownership handling and what facts user confirms. Do not silently pick a long-term debt deduction. Unknown/doubtful case → review.
- Decide whether to approve explicit metal/alloy policy, trading investment policy, rental timing, long-term share method, business cases. Otherwise defer. Keep agriculture, livestock, complex receivables and modern products out of automatic MVP until approved, testable and needed.
- Freeze data contract and file ownership; agree on minimal permitted integration edits. Update decision log with policy IDs, source links, owner, date and unresolved decisions. If a policy is unapproved, return needs_review for that case, not a pretend definitive number.

## 4. Scope / features

| ID | Feature | Priority | Owner |
|---|---|---|---|
| F01 | Read authorized existing accounts, as-of balances, FX, sync state | P0 | Technical |
| F02 | Store user-owned Zakat profile, dated confirmations/classifications and policy inputs | P0 | Technical |
| F03 | Hanafi cash, Nisab, Hawl, same-kind acquired wealth, qualifying debts | P0 | Rules |
| F04 | Confirm purpose, ownership, excluded/non-halal amount; personal/rental/operating property exclusion and unsupported cases | P0 | Rules + UI |
| F05 | Breakdown and warnings with reason codes, date, currency and rule version | P0 | Rules + UI |
| F06 | Zakat page, setup, review and results; accessible server-rendered forms | P0 | UI |
| F07 | Recalculate after source updates, incl. old add/edit/delete/import; show sync pending | P0 | Technical + UI |
| F08 | Authorization, regression, integration and rule tests; documentation | P0 | All |
| F09 | Trade shares, resale property, gold/silver with approved policies; optional trade inventory | P1 | Rules + Technical + UI |
| F10 | Monthly history / advanced automatic Hawl (separate enhancements) | P1 | All |
| F11 | Confirmed assessment snapshots, linked payments and revisions | P1 | Technical + UI + Rules |
| F12 | Complex receivables, long-term investments, agriculture, livestock, advanced instruments | P2 | Future / conditional |

P0 is first. No P1 until one end-to-end real-data flow works and core tests pass. Backdated recalculation is mandatory even if monthly chart and automated Hawl discovery are deferred. P0 must show unsupported accounts as review, not silently omit them. A partial subtotal can be displayed explicitly as an estimate of supported assets only. Do not display a definitive zero/due/paid when relevant information is unknown. If confirmed assessments/payments are not implemented, don't pretend to track them; preserve existing data and document that live estimates are not a liability ledger.

## 5. Product flow

1. Open dedicated Zakat page via minimal sidebar route. Use existing UI conventions.
2. First-time setup: Hanafi method label, reporting currency, approved Nisab policy and dated metal price(s), confirmed Hawl start/anniversary and continuity where known. Explain the confirmation and show missing data.
3. Read existing authorized accounts automatically. User reviews beneficial ownership, purpose, eligibility and additional dated facts (interest/excluded amounts, qualifying debt). Existing data shown read-only; Zakat settings saved only in Zakat tables. Ambiguous classifications default to review. User should not re-enter balances that already exist.
4. Review and calculate: value all supported items on assessment date, convert FX, deduplicate, evaluate group-level net wealth/Nisab/Hawl and per-group rules.
5. Results: eligible gross, excluded assets with reasons, qualifying debt, net, Nisab and basis, estimated amount, eligibility, date, warnings and source/rule explanation. No other-user records leaked in details or errors. Display pending sync and refresh after completion. For historical estimates use as-of facts.
6. Optional monthly history and confirmed payments (clearly separate from a projection). No auto-creation of transactions or goals.

## 6. Architecture / interfaces (proposed, not discovered paths)

Use repository-native Rails conventions. Technical partner verifies exact names and chooses final locations; likely isolated `app/models/zakat/`, new controllers/views, new migrations and tests. Keep calculator pure: no DB access or Current.user, clock, or network; inject validated snapshot/policy. Adapter handles DB/auth, persistence, date and sync concerns. Controller gets current authenticated user using existing conventions; scoped writes only to their own Zakat profile/settings and authorized sources.

Proposed logical data contract (Ruby objects or hashes, decimal values; not mandatory physical schema):

```text
AssessmentInput
  assessment_date, currency, rule_version, policy_id
  policy: nisab_basis, weights, prices_by_date, debt_policy, grouping_policy,
          optional_category_policies
  eligibility: capacity_confirmation, hawl_start, hijri_anniversary_or_confirmed_date,
               continuity_confirmation, provenance
  items[]: source_key, source_type, as_of, original_currency, source_amount,
           normalized_amount, ownership_share, confirmed_owned_exclusions,
           classification, purpose, supporting_facts, data_state
  liabilities[]: source_key, as_of, remaining_attributable_principal,
                 confirmed_eligible_amount, currency, normalized_eligible_amount,
                 linked_obligation_key, data_state
  history: relevant_date_snapshots / coverage + dated policy facts, sync_state, warnings[]

AssessmentResult
  assessment_date, currency, policy_id, rule_version
  completeness, eligibility_status, payment_status (unknown/not_tracked if absent)
  gross_eligible, eligible_deductions, net_zakatable, nisab, rate,
  estimated_amount, confirmed_due_amount (nullable), confirmed_anniversary
  groups[], breakdown[]: source_key, source_amount, included_amount,
                        reason_code, classification, data_state, as_of, rule_id
  warnings[]: code, severity, source_key (only authorized), explanation_key
```

Amounts can be unknown; don't serialize unknown as 0. Keep snapshots/outputs scoped to the user. Use exact decimal arithmetic, date-effective inputs, immutable input objects and deterministic rule logic. Explain whether estimate is supported subset or complete. No need to add global `zakatable` column to Account. Use unique constraints on profile + linked source/classification identity, foreign keys/ownership validation and date-aware values. Validate links server side; client-supplied account IDs never grant access. If storing confirmed assessments in P1, retain versions and payment links; ordinary P0 calculations remain derived and fresh.

## 7. Divide work into three parallel streams

### Partner 1 (product researcher) — UI / product
- Own Zakat routes/sidebar wiring (only approved edits), dedicated controllers/views/forms/translations, visual states and UI/request tests. Coordinate controller persistence calls with technical owner. Do not calculate money in views.
- Read product research + discovery UI guide. Start with contract-backed fake result fixtures for development/tests only; no fake production numbers. Build setup/review/result, included/excluded/review explanation, sync and empty states. Later replace mock inputs with actual adapter+calculator.
- Demo owner: prepare synthetic scenario using existing Sure workflows and time five-minute live demo. Document UX and limitations.
- Acceptance: new page accessible to authenticated owner only; saves valid settings through authorized interfaces, rejects tampered IDs; shows real result and clearly distinguishes unknown, estimated and due.

### Partner 2 (Hanafi researcher) — calculation engine
- Own new pure Zakat rule engine, rule reason codes, policy validation and calculator tests. Convert R01–R12 into implemented/tested subset; no database reads or UI. Do not independently pick disputed religious policies.
- Implement P0 monetary group eligibility/valuation rules using normalized inputs, exact decimals, Nisab, confirmed Hawl, same-kind income, qualifying debt, unknown states. Personal/rental exclusions require purpose confirmation. Test hypothetical examples and boundary cases. Coordinate whether adapter or engine applies ownership/exclusions exactly once.
- Optional P1 rules only when agreed; leave explicit review paths for P2.
- Document `docs/zakat/rules.md`: source links, policy decisions, assumptions, unsupported cases, version. Own religious discussion in demo.
- Acceptance: deterministic results, no duplicate accounting, no false definitive due, no unsupported policy guesses; pure tests pass.

### Partner 3 (technical researcher) — data adapter / integration
- Own discovery verification, new persistence models/migrations, authorized source reader, historical balances and FX, sync-state interface, data/integration/authorization tests. Coordinate with UI on service names; don't modify rule files.
- Inspect exact existing authorized read scopes, ownership rules, account type enum, liability sign, balance history semantics, valuations/anchors, investment cash vs holdings, FX lookup fallbacks, future records, sync lifecycle and import entry points. Verify fixture coverage and baseline tests. Read-only integration; no new core hooks unless team explicitly approves.
- Implement as-of adapter and user-scoped Zakat inputs. Query efficiently (batch/preload); use existing data rather than reconstructing a ledger. If historical facts absent, mark review. Fresh results after sync, historical change scenarios tested via actual repository path.
- Own `docs/zakat/architecture.md`, integration branch merge, regression summary and technical demo.
- Acceptance: actual persisted financial data flows through contract, other-user data never exposed, add/edit/delete/backdated import triggers updated derived results after existing synchronization; existing test files unchanged.

### Shared contract ownership

- Agree contract before branching. One designated editor (technical partner) changes shared contract/schema with other two reviewing. UI owns route/sidebar files; technical owns schema/migrations; rules owns calculator/reason codes. Each owns separate test files. No overlapping edits without coordination. Integrate a thin vertical slice early, then build in parallel.

## 8. Required test matrix (new tests only)

- Below/equal/above Nisab; exact 2.5% and threshold not deducted; debt below threshold; zero vs unknown; invalid values; legal capacity/ownership confirmation; incomplete history; lunar start/end and temporary dips; confirmed depletion vs transfer; income joins active Hawl.
- Cash balance 12,000 → 300 with hypothetical Nisab 8,000, confirmed Hawl and no debts. 10,000 cash with 2,000 qualifying deduction → 200 when net equals Nisab. Confirm historical start/end facts independently of current balance.
- Transfer across own accounts no change; split/goal/report exclusion no duplication; future transaction excluded from earlier date; prohibited interest remaining deducted once; debt payment matched once, loan+bill not two debts.
- FX at correct date; missing FX/price, stale sync → needs_review; mixed ownership, private accounts, unauthorized read and write IDs; no account ownership inferred from family access.
- Real-data integration: eligible cash 10,000 → 250; add historical expense 2,000 before due date (manual balance scenario where old entry actually changes materialized balance) → 8,000 → 200 after sync; edit/delete/import scenarios and verify historical as-of balance, not only today's balance. Use existing import/sync APIs; test anchor semantics. Do not hardcode balance changes contrary to repository valuation behavior.
- Investment/metal/trade cases only if enabled; unknown purpose and unsupported crops/livestock/crypto visible as review. If P1 monthly/payment added, test date-effective inputs, revisions, dedupe and preserved payments; no monthly summation.
- Controller/UI tests for navigation, setup, input validation, incomplete/empty/stale states and no data leaks; migrations apply/rollback in disposable DB. Existing relevant tests pass as baseline; report full suite result or explicit not-run reason.

## 9. Git and integration

One agreed `feature/zakat` integration branch. Work in separate branches/worktrees (`zakat/ui`, `zakat/rules`, `zakat/data`) from the agreed base. Share only committed contract/decision files first. Use isolated dev/test databases (worktrees alone don't isolate databases/ports). Commit focused changes. Review diffs and merge dependency order: contract + data and rules (coordinate interfaces), then UI; merge working vertical slice early and repeat. No force-push or automatic commits to main. Check legacy tests unchanged (e.g. compare modified/deleted paths against base; added test files allowed). Resolve schema/route conflicts with designated owner.

## 10. Timebox (suggested, adjust from actual time)

- 23:30–00:00: freeze policy, scope, contract and branch/file ownership; parallel discovery + baseline checks. Do not block all work on lengthy full suite; record results and keep it running locally where feasible.
- 00:00–02:00: three streams P0; early real-data vertical slice (one cash account + known threshold + confirmed anniversary).
- 02:00–03:00: integrate, authorization, backdated edit/delete/import, regression fixes. If P0 not done, drop P1.
- 03:00–04:00: polish/optional one approved asset enhancement only if core stable; docs and demo. Feature freeze, rest if feasible.
- 07:00–08:00: final smoke tests, demo rehearsal, push public submission branch, verify no secret data. Submit at 08:00. If further fixes pushed, submit again. Aim final submission by 09:30; hard close 10:00.

## 11. Codex prompts — run after source files are available locally

### Discovery / shared preparation (read-only)

> Read AGENTS.md, README, relevant repo docs, all three Stage 1 research files, both Stage 2 specs, and available Codebase Discovery/other skill reports. Treat research as requirements, not proof of exact APIs. Do not edit application code. Identify exact files/symbols and tests for authorized account scopes, as-of balances and signs, transaction/valuation/import sync, investments, FX, UI routes and components, migrations, and test commands. Report how to integrate additively and any conflicts or missing facts. Verify only against the pinned fork. Produce `docs/zakat/discovery.md` (or separate agreed research location) with evidence and baseline test report. Return proposed contract and explicit open policy decisions. Do not invent religious rules or APIs.

### Partner 1 implementation prompt

> Implement only the UI/product stream of `stage_2_zakat_feature_plan.md`, using the agreed shared contract and Hanafi reason codes. Follow guardrails and verified discovery. Use existing Rails/Hotwire/components and authorization patterns. Build setup, classification review, result explanation, missing/stale/estimated/due states. Use stub results only in tests/development fixtures until integration. Do not calculate Zakat in views, write finance records, or modify any existing tests or financial logic. Own only assigned files; request approval for additional existing-file edits. Add new tests/docs, run relevant verification, report changed files, tests and blockers. Commit only your assigned changes if instructed.

### Partner 2 implementation prompt

> Implement only the pure Hanafi rule engine and new unit tests for P0 R01/R02/R04/R05/R06 plus global and status rules in `zakat_hanafi_rules_for_codex.md`. Consume agreed normalized AssessmentInput and return deterministic AssessmentResult. Never query DB or mutate financial records. Use exact decimal arithmetic, group-level Nisab/Hawl, explicit approved policies, source/reason IDs and needs_review for unknown/disputed cases. Add only approved P1 after P0 passes. Do not choose missing policies or change existing tests. Document sources/assumptions/limitations and report tests and blockers.

### Partner 3 implementation prompt

> Implement only the technical/data stream of `stage_2_zakat_feature_plan.md`. Use verified existing auth scopes, financial models, dated balances/FX and sync patterns, read-only. Add scoped Zakat persistence and adapter to the agreed contract with new migrations, no destructive/core changes. Validate ownership/access and date-effective inputs, dedupe, avoid holdings/cash duplication, surface missing/stale data, test real add/edit/delete/backdated import after sync and cross-user access. Do not edit existing tests or rule/UI files. Run relevant regression checks and report exact commands/results, baseline failures, diff, remaining risks and docs.

### Integration review prompt

> Review full feature diff against agreed base. Confirm only approved existing-file additions and no changes to old tests or financial behavior. Verify end-to-end actual account data, authorization for reads/writes, decimal calculation, explicit Hanafi policy approval and unsupported cases, backdated add/edit/delete/import refresh after sync, missing data warnings, and migration safety. Run new tests and existing relevant/full suite where feasible; distinguish baseline failures from regressions and never weaken tests. Report exact commands, results, unrun checks and blocking issues; don't auto-fix outside assigned scope. Ensure docs match actual implementation, sources and known limits. Do not submit or push without explicit team direction.

## 12. Definition of done / submission

- Public fork and correct branch pushed; code, migrations, new tests, docs with selected policies and exact rule-to-source links, assumptions and known limitations. No claim of support for untested rules.
- Live feature shows existing financial data → explanation → real corrected estimate following historical change; supports user-specific ownership and permissions. Demonstration uses synthetic records only.
- Five-minute demo: ~1 min rules/choices, ~2.5 min product/live update, ~1.5 min architecture/testing/limits. Prepare discussion on net worth vs Zakat, lunar Hawl, policy gates, dedupe and why core remains unchanged.
- Portal submit 08:00 onward; each submission locks current commit, submit again after any later push. Finish before 10:00.

## 13. Current limitations / decisions made in this plan

This is a plan only; no repository code or tests were modified or executed here. Codebase Discovery and other skill outputs are pending; exact APIs/schema/test commands must be verified. Stage 1 product document explicitly lists unverified behavior; technical handoff reports local success and 8,425 demo records, not proof of complete history. Hanafi research identifies multiple policies requiring approval; choosing Hanafi alone does not settle fiat Nisab, alloys, long-term debt or modern investments. P0/P1 priorities, ownership assignments, suggested calendar and names are recommendations rather than team-confirmed decisions. Readiness of P0 depends on actual discovery and approval; no guarantee of complete school coverage.
