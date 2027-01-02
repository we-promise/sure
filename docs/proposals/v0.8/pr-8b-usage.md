# PR 8b: AI usage and the move to `/settings/ai` (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §19 item 8b, §10 (usage), §4.2
(spending limits and who sees spend) and §6 (the AI pages); [`pr-7c-family-keys.md`](pr-7c-family-keys.md),
[`pr-7d-features-consent.md`](pr-7d-features-consent.md) and [`pr-8a-health.md`](pr-8a-health.md).
**Status** (2026-12-17): built as draft #6547, `feat/ai-usage` on `feat/ai-health` (#6532), at the top of
the stack (worktree `~/src/sure-ai-8b`, test database `sure_test_ai_8b`). 8a's translations PR (#6566)
goes between them. English only; 8b's translations are draft #6613 (`i18n/ai-usage-locales`, worktree
`~/src/sure-ai-8b-i18n`, test database `sure_test_ai_8b_i18n`) — 18 usage locales plus the two families-index
labels in the 13 AI locales. Linked into stack #6612; `gh stack link` appended it at the top rather than
directly above #6547, and neither it nor the GitHub API can reorder a PR within a stack (that would need a
full-stack `gh stack modify` rebase), so its position needs a manual fix in the GitHub stack UI. Its diff is
correct regardless (31 files against `feat/ai-usage`).

**Reworked** (2026-12-22, call by @josh-sanders): the pages follow
[`ai-settings-pages.md`](ai-settings-pages.md), section "8b". It replaces this plan's
usage and prompts pages. Where the two differ, that document applies.

## Context

Redesign §19 8b: "everything AI is under one settings section, and an admin sees what each feature used
and cost." Today:

- Prompts and usage are the last AI pages outside `/settings/ai`, under "Advanced" in the menu.
- "Cost by Operation" lists only priced calls, so a feature on a local model doesn't appear at all.
- The page doesn't show who paid, although `llm_usages.family_key` has recorded it since 7c.
- A super admin sees one monthly total per household, not what it went on.
- **§10's rename of old `operation` values was never built.** Rows from before the upgrade still say
  `auto_categorize`, `process_pdf` and so on, so each feature's history is split over two or more names.

## Done when

- [x] Usage has one row per call, with its requests inside (exists since 2a; kept).
- [x] Every feature used in the period shows calls, tokens and cost, with or without a known price.
- [x] Calls from before the upgrade count under the same feature as new ones.
- [x] A family admin sees which calls ran on the household's own key.
- [x] A super admin sees each household's month per feature and model, on the operator's keys only, and can
      answer "why did we run out?" from that page (the support call below).
- [x] With one household, the usage page answers the same question and Households isn't in the menu.
- [x] `/settings/llm_usage` and `/settings/ai_prompts` redirect, keeping the date filter.
- [x] Screenshots are in the PR.

## Design

```mermaid
flowchart LR
  OLD["old bookmarks"] -->|301| U & P
  L[(llm_usages)] --> T["LlmUsage totals<br/>per feature and model"]
  T --> U["/settings/ai/usage<br/>family admin: any dates, all keys"]
  L --> S["Ai::Spend<br/>this month, operator's keys"] --> H["/settings/ai/families<br/>super admin: per household, feature and model"]
  F["/settings/ai/features"] -->|Advanced| P["/settings/ai/prompts"]
```

## User calls (@josh-sanders, 2026-12-17)

1. **The super admin gets a split by feature** on the Households page. No instance-wide usage page. Widened
   to feature and model after the support-call question below.
2. **The personal AI switch is fixed in 7d (#6517)**, not here (see "Before 8b").

## The support call this must answer

A family admin phones: "we've run out for the month." Limits are in dollars, so the super admin opens that
household and sees its rows, highest cost first:

| What they see | What they can suggest | Who changes it |
|---|---|---|
| Categories (shadow runs) has a cost | Turn comparisons off, or lower the rate | Family: AI features. Operator: rate on the routes page |
| Categories on Opus, with a high cost per call | Haiku for that feature | Family: its routes page. Operator: the instance route |
| Categories on an LLM, many calls | Jev, if the instance has it. Only Categories can use it | Same |
| Chat has most of the input tokens | A cheaper chat model | Same |
| An endpoint is at its own limit | Nothing in this household: all households share that limit | Operator: the endpoint's limit |

The page shows what was spent, and doesn't predict what a change would save.

## With one household

Nothing adapts today: a super admin who is also the only family admin gets a Households page listing
just themselves. In 8b the usage page is enough on its own for them:

| | One household | Several |
|---|---|---|
| Usage page | Feature and model table, "This month", and any limit reached | Same |
| Households in the menu | Hidden, unless a limit is already set there, so it can still be changed | Shown |
| Own-key split and pill | Only if the household added its own key | Same |

- The rule is one method, `Family#only_household?`, taken from `User#manages_instance_settings?`, which
  already ignores demo households. Who may manage the instance doesn't change.
- `/settings/ai/families` still opens by URL. The menu entry appears when a second household joins.
- **Not in 8b:** "Our routes" (7c) also overlaps "Routes" with one household. Hiding it is a separate call,
  because a customised route must stay editable.

## Before 8b: the fix on 7d

Pushed to #6517 as `8e4a17019`; not merged up.

The only "Disable AI" button is on the admin-only prompts page, and 7d's email to members links there.

- Add a "Use AI" toggle in its own section and form on Settings → Preferences (`DS::Toggle`,
  `user[ai_enabled]`, existing `redirect_to: "preferences"`). Its hint says what AI use sends.
- `AiConsentMailer` links to `settings_preferences_url`.
- Remove the button from the prompts page, and the `"ai_prompts"` case in `UsersController`.
- Tests: a member can open the linked page and switch AI off and on; saving the language leaves AI alone.

Push to #6517 and stop; @josh-sanders decides when it merges up. 8b doesn't wait for it: if 8b is built first, the
button moves with the page and goes at the merge-up.

## Steps

### 1. Rename old operations (migration `20261217000001`)

| Old | Feature key |
|---|---|
| `auto_categorize` | `categorize` |
| `auto_detect_merchants` | `detect_merchants` |
| `enhance_provider_merchants` | `enhance_merchants` |
| `process_pdf`, `process_pdf_vision`, `extract_bank_statement` | `extract_pdf` |
| `suggest_bill_setup` | `bill_setup` |

- These are the literal names in the v0.6 and v0.7 release tags; `chat` is unchanged. While building, check
  for names passed as variables too. Unknown names stay as they are and show as written.
- One SQL `UPDATE`, with no model classes. `down` does nothing, since three names become one.
- Only `schema.rb`'s version changes, edited by hand. The build runs the migration on no database.

### 2. Totals (`app/models/llm_usage.rb`)
- Replace `by_operation` and `by_model` with rows per feature and model: calls, input and output tokens,
  cost and calls without a price, for the current scope. Both pages use it. Cost is `nil` when nothing is priced, never $0.
- Features follow the AI features page's rows: Enhance merchants under Merchants, document search under
  Documents, shadow runs on their own row. That rule is `Ai::Health::Rates.feature`; move it to `Ai::Routes`
  so health and usage share it.
- `LlmUsage::Call` gains `endpoint` and `family_key?`.
- Remove what has no caller left: `for_operation`, and the `before_validation` for the old recorders once
  confirmed that only `UsageSubscriber` writes rows.

### 3. Usage page (`Settings::Ai::UsageController#show`, on `Settings::Ai::BaseController`)
- Same date filter (last 30 days by default), totals and last 100 calls.
- One **By feature and model** table, with the Households columns, replaces the two cost lists, so both
  people on a support call read the same rows.
- A limit that is stopping this household's calls shows at the top, the same alert as the keys page
  (`Family#ai_limits_reached`), endpoint limits included.
- A **This month** link sets the dates to the month the limits count.
- If the household used its own key in the period: cost split into "On this server's keys" and "On our
  keys", and an "Our key" pill on those calls.
- Feature names come from `ai_operation_name` instead of `humanize`.
- Rebuild the markup on `DS::Table`, `DS::Stat` and `DS::Pill`. This drops the raw red tints, the
  hard-coded "HTTP Status:" and `strftime`.

### 4. Households page
- `Ai::Spend.breakdown_by_family`: one query with the same month and operator-key scope as
  `by_family`, so the split always adds up to the total shown.
- Each household with usage gets a `DS::Disclosure` with a table, highest cost first: feature, endpoint /
  model, calls, input and output tokens, cost, cost per call. Shadow runs are their own rows.
- A household at its limit says so, and the page names any endpoint at its limit, since that stops every
  household's paid calls there.
- Models on the operator's keys are on the operator's own bill, so showing them reveals nothing new. Still
  hidden: own keys, own-key models and spend, prompts, chats and errors. The privacy line says so.

### 5. Prompts, routes and menu
- `Settings::AiPromptsController` → `Settings::Ai::PromptsController`, behaviour unchanged. An "Advanced"
  link at the bottom of the AI features page opens it (§6); it leaves the menu.
- Usage moves to the household AI section of `_settings_nav`. Update `SettingsHelper::SETTINGS_ORDER`.
- Redirects for one release, written `redirect(path: "/settings/ai/usage")` because that form keeps the query:

  ```ruby
  get "llm_usage",  to: redirect(path: "/settings/ai/usage"),   as: nil
  get "ai_prompts", to: redirect(path: "/settings/ai/prompts"), as: nil
  ```

  `as: nil` matters: `namespace :ai { resource :prompts }` generates the same helper name,
  `settings_ai_prompts_path`. Existing callers therefore need no edit. `settings_llm_usage_path` callers
  (two rule-confirm views, menu, helper) become `settings_ai_usage_path`.

### 6. Locales and docs
- Move the 39 `settings/ai_prompts/*.yml` and `settings/llm_usages/*.yml` files to `settings/ai/prompts/` and
  `settings/ai/usage/`, re-nesting their keys with a one-off script, so every existing translation is kept.
  Don't run `i18n-tasks normalize`. New strings go in `en` only; keys no longer used go from all locales.
- `docs/hosting/ai.md`: usage section, page paths, and the upgrade note (old operation names are rewritten,
  which matters to anyone querying the table). `docs/llm-guides/ai-pipeline.md`: where totals come from.

## Inserting the 8a translations later

8b doesn't edit the existing `settings/ai/<locale>.yml` files except `en`, so that PR should merge into 8b
cleanly. Then: branch it from `feat/ai-health`, merge it into `feat/ai-usage`, unstack, change 8b's base, and
relink with the new PR between #6532 and 8b. GitHub can't insert into a stack, so it gets a new stack number.

## Tests

- **Migration:** each old name, a current name and an unknown name.
- **Totals:** unpriced features appear with no cost; a retried call counts once; grouped features add up;
  shadow runs stay apart.
- **Usage page:** own-key split and pill only with own-key calls; another family's calls never appear;
  members and guests are refused.
- **Households:** one feature on two models gives two rows; shadow runs are separate; the split equals the
  total; an endpoint at its limit is named; own-key spend is absent; family admins are refused.
- **One household:** the menu entry is hidden; it shows with a second household or a limit set; a demo
  household doesn't count; `manages_instance_settings?` answers as before.
- **Redirects:** both old paths, with `start_date` and `end_date` kept.
- **Moved:** the prompts and usage controller tests, `test/system/settings/ai_prompts_test.rb`, and
  `settings_test.rb` (the "AI Prompts" menu entry goes).

## Verification

- `TZ=UTC PARALLEL_WORKERS=10 bin/rails test`, the settings and AI system tests, `bin/rubocop`,
  `bundle exec erb_lint --lint-all`, `npx biome check`, `bin/brakeman`.
- Editor's pass with `rails-editor-review` before the PR.
- On sure-dev, once @josh-sanders agrees to point the pod at this worktree and migrate it: make a chat and a categorize
  call on Ollama (unpriced) and Kilo, then compare both pages with SQL totals and open both old URLs.
- Draft PR with screenshots, linking the plan, then:
  `gh stack link --base refactor/ai-plumbing-2 6201 6202 6203 6204 6264 6268 6294 6356 6421 6444 6443 6445 6517 6521 6518 6529 6532 <8b>`

## Size

318 new production lines, plus moved files. That is under the 1,000–3,000 guide, and it is one outcome.

## Compliance with the spike register and redesign

| Entry | 8b |
|---|---|
| One `llm_usages` row per request, shown per call (§10, register) | Kept; totals count calls |
| RubyLLM's own ledger is never displayed (§10) | Reads only `llm_usages` |
| Operation values become feature keys (§10) | Step 1, overdue from PR 2 |
| Shadow spend shown separately (§8.2, 7e) | Own row |
| The super admin never sees own-key spend (§4.2, 7c) | Households uses operator-key rows only |
| Unknown costs stay unknown (workbench review R24.2) | No cost shown, and unpriced calls are counted |
| Prompts behind "Advanced" on the AI features page (§6) | Step 5 |

## Known limits

- Prompts no longer appears in settings search, which is built from the menu.
- A prompts page left open during the upgrade can't save, because only GET redirects.
- Limits count the UTC month; the usage page uses the household's time zone, so the two can differ by a few
  hours' calls at the month's edges.
- Households shows the current month only.
- Renaming an endpoint splits its rows in the table; `llm_usages.provider` stores the name.
