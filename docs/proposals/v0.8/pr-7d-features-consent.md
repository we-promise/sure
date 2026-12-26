# PR 7d: The family AI features page and consent (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §5.5 (indexing), §6
("Consent and family settings") and §19 item 7d, and
[`pr-7b-instance-ai-pages.md`](pr-7b-instance-ai-pages.md) and
[`pr-7c-family-keys.md`](pr-7c-family-keys.md). Register rows: "Two-level consent", "Indexing
stored statements when Documents is turned on" and "Turning Documents off deletes the copies…"
in [`rubyllm-spike-report.md`](rubyllm-spike-report.md).
**Status** (2026-12-16): built, draft PR #6517 (`feat/ai-features-consent`, worktree
`~/src/sure-ai-7d`, test database `sure_test_ai_7d`), stacked on #6445 (`i18n/ai-family-locales`,
7c's translations) at the top of stack #6292. Its translations PR #6521
(`i18n/ai-features-locales`) follows above it. 6c follows the stack on `main` as #6574. Closes
#4779.

**Reworked** (2026-12-22, call by @josh-sanders): the pages follow
[`ai-settings-pages.md`](ai-settings-pages.md), section "7d". It replaces this plan's
turn-on confirmation, the cards and where "On" comes from. Where the two differ, that document applies.

## Outcome

A family admin sees every AI feature that can send the household's data, what each one sends
and where it may go, and turns each one on or off. Members are told by email when a background
feature starts sending their transactions. An upgrade changes nothing that runs today.

## Done when (§19 7d)

- [x] **Six rows.** The AI features page lists Chat, Categories, Merchants, Bills, PDF import and
      Documents, in that order. Each row has a switch, its data manifest, the endpoints its
      route may use (marked local or cloud), and its status.
- [x] **Each on its own.** Each row turns on and off on its own. Turning chat off leaves the
      rest running, and MCP keeps working.
- [x] **Consent covers what was shown.** Consent is stored with the manifest the admin saw. A
      release that makes a feature send more asks again (`:consent_outdated`). One that sends
      less doesn't.
- [x] **Members are told.** Members get one email when background features are turned on.
- [x] **Upgrade.** Everything that runs today keeps running, and nothing new starts. An
      `mcp_only` family gets chat switched off and keeps MCP. Its bills AI comes back, because
      `mcp_only` turned it off only as a side effect.
- [x] **Documents.** Turning Documents on indexes the stored statements not yet indexed.
      Turning it off deletes nothing.
- [x] **Onboarding (#4779).** An answer changes the household only for an admin who is its only
      member and chooses AI, and then only to turn every row on. Answering again never withdraws
      anything.
- [x] Screenshots of the page in the PR.
- [x] **Member switch** (added 2026-12-17, from PR 9). A family admin can turn AI off for one member or
      guest (`users.ai_allowed`). That person sees who turned it off and can't turn it back on.
      Features running on the household's consent carry on. Allowing them again restores their
      own choice: an admin can't turn AI on for someone.

## Design

```mermaid
flowchart LR
  subgraph Request or job
    R[Ai::Router.resolve] -->|configured, capable| C[Ai::Consent.denial]
  end
  C -->|no entry for the consent key| N[:no_family_consent]
  C -->|current sends not within the agreed| O[:consent_outdated]
  C -->|chat, bills, search: own switch off| U[:user_disabled]
  C -->|nil| L[cost limits, then a Plan]
  subgraph AI features page
    P[family admin] -->|turn on / off / review| F[(families.ai_consents)]
    P -->|background rows turned on| M[AiConsentMailer → each member]
    P -->|Documents turned on| J[IndexStoredStatementsJob]
  end
  F --> C
```

### What exists today (top of the stack, #6445)

- `Ai::Consent.denial` (`app/models/ai/consent.rb`) checks:
  - `:assistant_off` for chat when `assistant_type == "mcp_only"`;
  - the user's switch for `:user` features (not for PDF import, and not for a job's `embed`
    with no user);
  - for `:family` features, `Family#ai_consented?`. That method is a stand-in: any active admin
    with `ai_enabled` counts as consent.
- `Ai::Routes` already has `consent_keys` (six rows), `row_key`, `sends_for(key)`, and the
  `ai.consent_rows.*` and `ai.sends.*` texts.
- 7b's `/settings/ai/features` holds only the assistant-type select. 7c's routes page says "To
  turn a feature off, use AI features" with no link.

### Schema (one migration, current Rails version; schema.rb edited by hand, never run here)

| Change | Detail |
|---|---|
| `families.ai_consents` | jsonb, not null, default `{}`. One entry per consent key the family agreed to: `{ "categorize" => { "sends" => [...], "at" => "<ISO 8601>", "by" => "<user id>" } }` |
| `families.assistant_type` | Kept. `mcp_only` rows become `builtin`, and a check constraint `builtin`/`external` is added |

**Data migration** (SQL only, no models). It keeps what runs today, nothing more:

| Consent key | Consented for families where |
|---|---|
| `categorize`, `detect_merchants` | an active admin has `ai_enabled` (today's stand-in) |
| `shadow_categorize` | the stand-in holds and `categorization_shadow_rate > 0` |
| `chat` | any member has `ai_enabled`, and `assistant_type` isn't `mcp_only` |
| `bill_setup`, `extract_pdf`, `embed` | any member has `ai_enabled` |

Each entry gets the key's current `sends_for`, the migration time, and `by: nil` (recorded as
"upgrade"). Families with none of these start with every row off, as new families do. `down`
removes the column and the constraint. It doesn't restore `mcp_only`, because its rows can't be
told apart from `builtin` afterwards.

### Consent

```ruby
module Ai::Consent
  def self.denial(feature, family:, user:)
    if family
      key = Ai::Routes.consent_key(feature)
      return :no_family_consent unless family.ai_consented?(key)
      return :consent_outdated  unless family.ai_consent_covers?(key, Ai::Routes.sends_for(key))
    end
    :user_disabled if Ai::Routes.fetch(feature)[:consent] == :user && !switch_on?(feature, user)
  end
end
```

- **Family consent comes first, for every feature.** A user feature now needs the family's row
  on and the member's own switch.
- **The user switch keeps 2b's rule.** `switch_on?` is unchanged:
  - chat, bills and Documents search need `users.ai_enabled`;
  - PDF import doesn't, because the upload is the ask (`ASKED_BY_UPLOAD`);
  - a job's `embed` with no user doesn't.
- **No family** (an eval dataset, a health probe) sends no household's data, as today.
- **Removed:** `:assistant_off` and its text, `Family#assistant_enabled?`, and `mcp_only` in
  `ASSISTANT_TYPES`.
- **Added:** `:consent_outdated` joins `Ai::Availability::REASONS`, its member and admin text,
  and `ai_routing_matrix_test`'s reason messages.
- **`Family::AiSettings`:**
  - `ai_consented?(key)` is `ai_consents.key?(key.to_s)`.
  - `ai_consent_covers?(key, sends)` is whether `sends` is within the stored list.
  - `consent_ai!(keys, by:)` writes the current `sends_for` for each key, and
    `withdraw_ai_consent!(key)` removes the entry.
  - Both take a row lock, so two admins saving at once don't lose an entry.

### Pages

| Page | Who | Shows |
|---|---|---|
| AI features (`/settings/ai/features`) | family admins | A tracing line (content mode only), then six rows. "Turn on all" shows while every row is off |

- **A row** (`app/views/settings/ai/features/_row.html.erb`) shows:
  - the name (`ai.consent_rows.*`) and a switch;
  - **Sends:** the manifest from `sends_for`, in plain words (`ai.sends.*`);
  - **May use:** the endpoints in the family's route for the row's features
    (`Family#ai_routes_for`), each with a local or cloud `DS::Pill`;
  - **Status**, from `Ai.availability(feature, family:)`: On; Off; "Needs review: now also
    sends …" with "Review and turn on" for `:consent_outdated`; or "Unavailable: <reason>" with
    the fix beside it (7b's `Availability#detail`).
- **Chat:** 7b's chat-mode select ("Built-in" or "External assistant") sits in the Chat row,
  shown only when the chat route lists an agent endpoint (§6 "Only controls that do something").
- **Documents:** when it's off, the row adds "Copies already indexed stay where they are". When
  it's turned on, it says the stored statements are being indexed.
- **Tracing:** in Langfuse content mode, one line at the top: "Also traced to: <host> (prompts
  and answers)". `Ai::Instrumentation.trace_host` gives the host and is shared with the eval
  client's lookup. Metadata mode sends no content and isn't shown.
- **Turning a background row on** shows a confirm naming what it sends and that every member
  will be emailed. "Turn on all" covers every row in one confirm and sends one email per member.
- **Members** (not admins) who open the page are redirected, as today (`require_admin!`).
- **7c's routes page:** the "Not configured" warning links "AI features" to this page.

### Mail

- `AiConsentMailer.background_turned_on(user:, keys:, by:)`: one email per active member per
  save. It lists the background rows turned on together and what each sends, and links to the
  member's own AI setting.
- Not sent to the admin who saved, and not sent for user features: a member decides those with
  their own switch.
- Each email is sent with `deliver_later`, in the member's locale (`user.locale.presence ||
  family.locale`), with `log_arguments` off, as `PdfImportMailer` does.

### Documents

- **The Documents row alone decides indexing** (call 2). `Family#embedding_allowed_for?`
  becomes `Ai.available?(:embed, family: self)`. The uploader's switch no longer matters,
  either at upload (`IndexAccountStatementJob`, `IndexFamilyDocumentJob`,
  `AccountStatement#index_in_vector_store_later`) or at catch-up.
- **Catch-up:** turning Documents on enqueues `IndexStoredStatementsJob(family)` on `embed`'s
  lane. It walks the family's statements not yet indexed and calls `index_in_vector_store!` on
  each, which #3422's idempotency key and row lock already make safe against `ProcessPdfJob`.
  An `embed` route that appears later for a family with Documents on is 7e's (with its route
  confirm).
- **Off deletes nothing** (call 1). Search stops (`search_documents` is under the `embed` key),
  and the copies stay until 7e's confirm.

### Onboarding (#4779)

- Every answer writes only the answering user's own switch (`ai_enabled`), as #5808 does for
  members. Today an admin's switch is also the stand-in for family consent. After 7d it isn't,
  so an admin's "No AI" turns nothing off for the family.
- A new family starts with every row off, so "No AI" leaves every family feature off with no
  write.
- **A sole admin's answer turns the household on** (call 8): while every row is off and the
  instance has an AI model, an admin who is the household's only member and chooses Built-in or
  External also turns every row on (`User#turns_on_household_ai?`, then
  `Family#turn_on_ai_features!` with `by:` the admin). The step says so, with what each row sends
  folded beneath. Nothing at onboarding turns a row off.
- In a household with other members, the admin panels link to the AI features page instead.
- The step's wording says what each choice covers.
- With the routing table's `sends:` list as #4779's audit, 7d closes #4779.

### Code

| Piece | File |
|---|---|
| Migration | `db/migrate/<version>_add_ai_consents_to_families.rb`, `db/schema.rb` |
| Consent | `app/models/ai/consent.rb`, `app/models/ai/availability.rb`, `app/models/family/ai_settings.rb` |
| Indexing | `app/models/family/vector_searchable.rb`, `app/jobs/index_stored_statements_job.rb` |
| Page | `app/controllers/settings/ai/features_controller.rb`, `app/views/settings/ai/features/**`, `app/helpers/settings/ai/features_helper.rb` |
| Tracing host | `app/models/ai/instrumentation.rb` (`trace_host`), `app/models/eval/langfuse/client.rb` |
| Mail | `app/mailers/ai_consent_mailer.rb`, `app/views/ai_consent_mailer/**` |
| Chat visibility | `app/views/layouts/application.html.erb`, `app/views/layouts/shared/_head.html.erb` (`assistant_enabled?` → `Ai.availability(:chat, …).offered?`) |
| Onboarding | `app/models/user.rb` (`save_onboarding_tools_and_ai`), `app/views/onboardings/tools.html.erb` |
| 7c link | `app/views/settings/ai/family_routes/_feature.html.erb`, `off_warning_html` |
| Locale (English only) | `config/locales/views/settings/ai/en.yml`, `config/locales/models/ai/en.yml`, `config/locales/mailers/ai_consent_mailer/en.yml`, `config/locales/views/onboardings/en.yml` |
| Docs | `docs/hosting/ai.md`, `docs/llm-guides/ai-pipeline.md` (consent reasons, adding a feature to consent), regenerated by `bin/rails ai:routes_doc` |

## User calls (@josh-sanders, 2026-12-16)

The plan was reviewed for simplicity ("keep it simple stupid"); calls 5–7 came from that review.

1. **Documents off keeps the copies already indexed.** It stops indexing and search, and deletes
   nothing. 7e's confirm is the only place copies are deleted. (Redesign §5.5 "not decided yet"
   → decided.)
2. **The Documents row alone decides indexing.** Catch-up indexes every stored statement, and
   the upload path stops checking the uploader's switch. One rule for both paths; otherwise a
   member's statement skipped at upload would be indexed at the next catch-up anyway. (§5.5 →
   decided.)
3. **The user switch keeps 2b's rule.** Chat, bills and Documents search need the member's
   switch. PDF import doesn't, because the upload is the ask. The migration doesn't touch
   `ai_enabled`. (§6 "PR 7's decision" → decided.)
4. **Tracing is shown, not re-asked.** The page names the trace host once, at the top. Turning
   content mode on or changing `LANGFUSE_HOST` doesn't make consent outdated.
5. **The migration keeps what runs today, nothing more.** The redesign's clause for families
   with active AI rules is dropped. It assumed rule-driven AI runs without consent, but today's
   rules already need the stand-in (an active admin with `ai_enabled`).
6. **`embed`'s manifest per store (whole files or chunks) moves to 7e.** `embed`'s route is
   instance-only until 7e, which owns route moves and their confirm. 7d keeps one
   `depends_on_vector_store` line, whose text already covers both.
7. **`assistant_type` stays, and `families.chat_mode` is not added.** `mcp_only` is removed
   (chat's row replaces it), and a check constraint keeps `builtin`/`external`. The page calls
   it "Chat mode". This avoids a rename across ~25 test files, the layout, a helper and a `down`
   migration, for no change in behaviour.
8. **Onboarding turns a sole admin's household on (2026-12-16, after the build).** Linking to the
   page alone left an admin who chose AI with none: their switch on, every row off. A first
   version asked a separate, unticked household question; review found it duplicated the AI
   choice, and its unticked state recreated the trap. So an admin who is the household's only
   member and chooses AI turns every row on, and the step says so with what each sends. Both
   levels stay opt-in: "No AI" is the default, and choosing AI with the list shown is the active,
   informed choice. #4779's fix holds, since the answer decides for no one else. With other
   members, the household is decided on the AI features page, where they are emailed.

## Technical calls

- **Consent is checked in the router only.** Every LLM path goes through `Ai::Router`, so queued
  jobs, the API and MCP's AI tools are covered with no check of their own. A job queued before
  a withdrawal is refused when it runs (`Ai::Error::Unavailable`, already discarded by
  `GenerationJob`).
- **The admin who saved isn't emailed**, since they just saw what each row sends.
- **`by: nil` marks the upgrade's entries.** The page shows "On since the upgrade".
- **No consent history.** The entry holds the last agreement (who, when, what), which is what
  §6 (M5) asks for.
- **Each row saves on its own** (built): one button per row, with a confirm before a row turns
  on, and the row lock in `consent_ai!`. A whole-page form would have needed a confirm naming
  only the rows that changed.

## Calls made during the build (2026-12-16)

- **Chat surfaces follow the Chat row** (`Family#ai_consented?(:chat)`), not
  `Ai.availability(:chat).offered?`: an instance with no chat model still shows the sidebar and
  its set-up message, as today. Only the row hides it, as `mcp_only` did.
- **Who is told how to fix a consent reason:** `no_family_consent` and `consent_outdated` name
  Settings → AI features to a family admin (`admin?`), not only to whoever manages the instance.
- **The migration keeps its own copy of each key's `sends`**, so it doesn't change when the
  routing table does; a later release that sends more pauses the row, as intended.
- **Catch-up queues one `IndexAccountStatementJob` per statement without a copy**, reusing its
  failure logging, rather than indexing inline. `ProcessPdfJob` also asks
  `Family#embedding_allowed?`, so every upload path reads the Documents row.
- **The mailer's arguments are logged as usual**: a member, the row keys and the admin carry no
  financial data, unlike `PdfImportMailer`'s reading.
- **`trace_host` isn't shared with the eval client**, whose lookup also reads a region; it uses
  the Langfuse initializer's default host.
- **Onboarding:** one admin line, in all three panels, links to AI features. An admin whose Chat
  row is off isn't told the assistant is unavailable, since the link is the fix.
- **Chat mode select:** shown in the Chat row only with an agent route (or while already
  external). 7b's set-up hint for instance managers is dropped.
- **Demo families** get every row on, as their users have AI on.
- New constants: `Ai::Routes::CONSENT_ROWS` (page order) and `Ai::Routes.background?(key)`.

## Tests

- **`test/architecture/ai_consent_test.rb`** (new):
  - Every feature is refused with no family entry for its key, and allowed with one.
  - A key whose `sends` grows gives `:consent_outdated`; one that shrinks doesn't.
  - Each row turns on and off on its own, and chat off leaves the other five.
  - A queued generation and an API chat are refused after a withdrawal.
  - MCP's tools work with chat off.
- **`Ai::Consent` / router:** family consent before the user switch; PDF import without the
  switch; no family means no family check. The `mcp_only` cases in `router_test` are replaced.
- **Migration:**
  - an `mcp_only` family gets chat off, with bills and MCP on;
  - a stand-in family keeps its background features;
  - a family where only a member has AI on gets only the user keys;
  - a shadow rate gives `shadow_categorize`;
  - a family with nothing gets nothing.
- **Mailer:** one email per member per save, in the member's locale; none to the admin who
  saved; none for user rows.
- **Indexing:**
  - Catch-up indexes each stored statement once, including one whose uploader has the switch
    off.
  - A statement being processed by `ProcessPdfJob` at the same time isn't indexed twice.
  - A vault upload by a member with the switch off is indexed while Documents is on and not
    while it's off.
- **Onboarding:** a sole admin choosing AI turns every row on; with other members, no answer
  changes `ai_consents`; answering again withdraws nothing.
- **Controller:** family admins only; a save writes the agreed `sends`; "Turn on all"; the
  chat-mode select only with an agent route.
- **Updated:** the tests that set `assistant_type: "mcp_only"` or read `assistant_enabled?`
  (router, conversation, chats and API chats, MCP, onboarding, pages, smart fills, insights
  helper, chat reservation, user, sidebar, portfolios, `support/ai_legacy_setups.rb` "M5"), and
  the fixtures that relied on the stand-in. Families in fixtures that run AI get `ai_consents`.
- **System test:** a family admin turns Categories on (confirm, email queued), sees the endpoint
  pills and the status, turns Chat off (the chat link goes from the nav), and turns it back on.

## Size (guide: ~1,000–3,000 new production lines)

| Part | Estimate |
|---|---|
| Migration and data migration | ~120 |
| Consent, `Family::AiSettings`, availability | ~150 |
| AI features page, controller, helper, locale | ~650 |
| Mailer and catch-up job | ~150 |
| Onboarding, `mcp_only` removal, chat visibility | ~80 |
| **New production lines** | **~1,150** |

## Compliance with the spike register and RubyLLM

| Register entry or RubyLLM note | 7d |
|---|---|
| Two-level consent: the family per feature, then the member (§6) | Built: family consent for every feature, then the member's switch for chat, bills and search |
| Indexing stored statements when Documents is turned on (from PR 7, #3422's idempotency key and row lock) | `IndexStoredStatementsJob`, via `index_in_vector_store!` |
| Turning Documents off deletes cloud copies; catching up skips uploaders with the switch off (not decided) | **Decided 2026-12-16:** off deletes nothing (7e's confirm does); catch-up and upload follow the Documents row only |
| `search_family_files` always listed, falling back to metadata search with the router's reason | Unchanged; the reason can now be `:no_family_consent` or `:consent_outdated` |
| MCP keeps working, `mcp_only` families included | Chat's row off replaces `mcp_only`; MCP isn't gated by chat |
| RubyLLM | 7d calls no RubyLLM API. No upstream change since 2.2.3 affects it |

## Known limits and follow-ups

- **No endpoint checkboxes** (call by @josh-sanders, 2026-12-17): the household's routes (7c) decide
  where its data goes.
- **Enhance merchants** stays available to a member who is switched off, because it runs on the
  household's Merchants row.
- **Shadow comparisons:** the switch is 7e's. 7d's migration keeps today's shadow runs on, with
  no UI to change them until 7e.
- **`embed` per store:** moving `embed` between a vector store and an embedding model doesn't ask
  again until 7e.
- **Background features still process a member's private accounts** (§20), as today.
- **The email is the only notice.** Sure has no in-app notifications.
- **Translations:** English only here; the 13 other locales follow in `i18n/ai-features-locales`.
