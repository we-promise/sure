# PR 6: chat on RubyLLM's persisted chat (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §5.5, §8.4, §12, §18 and §19 item 6,
[`chat-storage-spike-report.md`](chat-storage-spike-report.md),
[`rubyllm-spike-report.md`](rubyllm-spike-report.md) and
[`rubyllm-workbench-comparison.md`](rubyllm-workbench-comparison.md). The redesign holds the
target; this plan holds the spikes still to run, the migrations, the simplifications and how PR 6
is cut into PRs.
**Status** (2026-12-03): planned, not built; spikes A and B done, C's offline part done (results below). Code references are to
`fix/ai-suggestion-status-catchup` at `fa1e34290` (#5896) and RubyLLM 2.2.3. The stack's top is now #6087 (`feat/ai-document-reading`, on #6086 `feat/document-file`); PR 6 is built on it.
The decisions below marked as calls are calls by @josh-sanders, 2026-12-03: approvals in PR 6 with
destructive tools asking by default (a family or user setting with PR 7), a message sent mid-turn
joining the running turn, deleting only the chat paths of the old providers, sizing PRs by added
lines as a guide, and PR 6 continuing stack #5504.

## Context

PR 6 of the AI plumbing redesign (`ai-plumbing-redesign.md` §8.4, §5.5, §12, §18, §19 item 6) moves chat off Sure's hand-rolled stack onto RubyLLM 2.2's persisted chat (`acts_as_chat`/`acts_as_message`), driven by `Ai::Conversation`. The hand-rolled stack is `Assistant::*` plus the chat paths of `Provider::Openai` and `Provider::Anthropic`. The storage decision is already made (chat-storage spike, part 5), and §19 asks for a re-run of that spike, plus seven cases, before the driver is built.

This plan covers:
- the spikes;
- the target design, with the spike report's and redesign's decisions reviewed;
- the migrations, in detail;
- the simplifications and improvements PR 6 makes;
- what to take from rubyllm-workbench;
- delivery as feature PRs (6a–6e, then 6f and 6g) that **continue stack #5504** above #6087. There is no new stack.

**PR size:** about 1,000–3,000 added lines each, as a guide, not a rule. The count excludes `db/schema.rb`, cassettes and generated OpenAPI. Deletions don't count.

### Where things stand
These facts were checked on the #5896 tip `fa1e34290` with RubyLLM 2.2.3, the latest release.

- **What's missing.** There's no `converse` and no agent mode on the transports. Chat bypasses the router (`User#ai_available?`), and `Ai::Consent` doesn't check `mcp_only`.
- **Temporary gate lines:** `Ai::Sequencer.hold_for_chat` (`sequencer.rb:148-163`, called from `responder.rb:125`) and `external_chat`/`chat_endpoint` (called from `external.rb:83`).
- **Code that goes.** About 2,500 runtime lines:
  - Responder 240, Builtin 104, Provided 16, Base 11, FunctionToolCaller 78, HistoryTrimmer 55;
  - provider chat paths, about 1,700;
  - External plus Client, 279.

  `Chat` (338 lines) loses its watchdog and error-payload code.
- **What stays, because other code uses it:**
  - `TokenEstimator` and `TokenBudget`;
  - `External::ModelCatalog` (the hostings page);
  - the config-reading parts of `Provider::*` (AiHealth, LegacyEnvConfig, hostings, `User#*_configured?`). PR 7 deletes them.
- **Today's schema** (all uuid primary keys, `gen_random_uuid()`, Postgres 16):
  - `chats`: `title`, `user_id`, `error` jsonb, `instructions` (unused), `latest_assistant_response_id`.
  - `messages`: STI `type`, `content`, `status` (pending/complete/failed), `ai_model`, `reasoning` (never set to true by the app), `debug` (unused), `provider_id` (unused).
  - `tool_calls`: STI `type`, `message_id`, `provider_id` (not null), `provider_call_id`, `function_name`, `function_arguments`/`function_result` jsonb, `extra_content` jsonb (Gemini signatures, #3979).
- **The `ruby_llm_usages` rule today.** `ai-pipeline.md:59`, `config/initializers/ruby_llm.rb` and `ruby_llm_setup_test` all say "never create it".
- **Round cap.** It's ENV `ASSISTANT_MAX_TOOL_CALL_ITERATIONS` (default 8); `Setting.ai_max_tool_rounds` doesn't exist. `Setting.ai_response_timeout` exists (90 s, with a 30 s floor).
- **API retry** (`api/v1/messages_controller.rb:28`) is broken, and its test is skipped.
- **The mobile app depends on these fields:**
  - STI `type` strings;
  - non-null `content`;
  - `model`;
  - `tool_calls[]` with arguments as an object;
  - `chats.error`.

  It detects a finished reply when `content` stops changing between polls.
- **Allowlists PR 6 empties:**
  - `ai_agreement_test.rb:15` (7 entries);
  - `ai_feature_guard_test.rb:14` (7 actions).

  `ai_lane_test` and `ai_nested_call_test` name `AssistantResponseJob`.
- **What RubyLLM 2.2.3 provides that the plan didn't count on:**
  - `before_request { |payload| }`;
  - approvals as questions (`pending_questions`, `answer`, `decline`, `approve(remember:)`);
  - a `reply_error` column;
  - `around_claim_renewal`;
  - `with_compaction`;
  - `with_context_budget(per_result:, per_request:, window:)`;
  - `broadcasts:` on `acts_as_message`;
  - generator templates for `ChatResponseJob` (`complete`, then `retry_job if running?`) and `ResumeInterruptedChatsJob` (`Chat.interrupted`).

  `RunClaims.process_exits_by` (releasing claims on shutdown) is wired for Solid Queue only.
- **Uuid keys.** The install template makes `ruby_llm_tool_calls.tool_call_id` unique across all chats, and local servers may reuse short ids such as `call_0`. The gem's `messages_association.order(:id).last` (`chat_placeholders.rb:52,58`, `chat_methods.rb:789`) looked like a second problem with random uuids, but spike A showed it isn't: the association's own `order(:created_at, :id)` comes first.
- **Responses API.** RubyLLM uses OpenAI's Responses API by default: stateless (`store: false`), replaying encrypted reasoning each round. It doesn't chain with `previous_response_id` (crmne/ruby_llm#1724, open). The OpenAI provider picks it even when `openai_api_base` points at llama.cpp or Ollama; the gem's per-provider setting `config.<slug>_protocol = :chat_completions` switches it.
- **Upstream, unreleased or open:**
  - merged on `main`, not in 2.2.3: #1759 (cancel a chat waiting on a person), #1824 (approval marked accepted), #1789 (resume an unfinished reply below new instructions);
  - open: #1755, #1751, #1743, #1809 (cancel and interrupt edge cases);
  - open: #1832/#1834 (Rails escapes `&`, `<` and `>` in Hash tool results).

### Related work
- **#5784 (4c)**, **#5896 (capsule-only)**, **#6086 (`DocumentFile`)** and **#6087 (the shared document reading)** sit below PR 6 in the stack.
- **#5711 (dgilperez):** Retry after a failed reply that ran tools. Port the cases that still apply to the new driver (about a dozen of its 29 tests), not its code. Tell the author once.
- **#5948 (mrkaye97):** the chat Stop button. A follow-up was promised in a review comment there (2026-12-01). If it merges into `main` first, 6b replaces its stop with `chat.cancel` and keeps its tests; otherwise 6b supersedes it, with one comment.
- **#5708 (dgilperez, stacked on #5734):** `annotate :read_only/:additive/:destructive`. 6c needs it, so 6c left the stack: it's #6574, a PR on `main` once the stack and #5708 have landed (call by @josh-sanders, 2026-12-17).
- **#3783:** per-user notes go into the prompt locals.
- **#3442:** a seeded assistant message with no model call.
- **#4239/#5163:** Dig in with AI.
- **#5634 and #5967:** pagination and `last_message_at`; keep the API contract.

## Review of the decisions: what stands and what changes

1. **Storage on RubyLLM's persisted chat: stands.** Workbench runs it on 2.2, and 2.2.1 fixed the claim bugs the spike touched.
2. **`ruby_llm_usages`: the rule changes.** The spike report "called (a): create it", while merged 2a forbids it.
   - The gem *reads* the table: `NativeContent` uses each message's usage rows to decide whose reasoning and signatures to strip. "Sure never reads it" is therefore wrong; the history's correctness depends on it.
   - PR 6 creates the table, owned by the family, and sets `RubyLLM::Accounting::Usage.ledger = nil`: spike A showed one-off calls (generations) then write nothing there, while the persisted chat still writes its rows.
   - `llm_usages` stays the store Sure displays.
3. **Driver: `complete`, not a loop of `step`.** `complete` holds the claim for the whole loop, renews it on a heartbeat, takes steering messages and handles approvals.
   - The driver is `with_tool_options(rounds: cap)`; on `ToolRoundLimitError`, one more `complete` with `choice: :none`; and the deadline through `chat.cancel` from a timer.
   - Workbench's second lease and write-point fence aren't copied: two layered leases is a trap its own review names. Spike B confirms.
4. **History: §8.4 says there's no hook. There is one, and a better design.**
   - **Same-model state across endpoints.** Register each Sure endpoint as its own RubyLLM provider slug: `Class.new(RubyLLM::Providers::OpenAI) { protocol :responses, ...; protocol :chat_completions, ... }` (protocols aren't inherited), then `RubyLLM::Provider.register`. RubyLLM's own `NativeContent` rule, which compares the slug and the model, then strips a local endpoint's reasoning before a cloud endpoint sees it, with no Sure filter. Spike A confirmed it with the same model id on two slugs. A message with no usage row (every migrated one) has no known producer and replays as it is, so migrated Gemini signatures keep going out as `extra_content`, as they do today.
   - **Trimming:** `with_context_budget(window: model.context_window, per_request: 0.7)`, plus `with_compaction` where the provider has it. An overflow becomes `reply_error` "too long, start a new chat". The budget trims tool results only, so `HistoryTrimmer`'s dropping of whole old turns stays, moved into `Ai::Conversation`: it removes them from the in-memory chat (`to_llm.messages`) before `complete`, in steps so the cached prefix holds, and the rows stay (spike C). Without it a long chat on a 4k local model would stop where today it goes on.
   - **Fallback:** the public `before_request` payload hook.
5. **Gemini's placeholder signature (§5.5) is dropped.**
   - **What it is.** Gemini 3 signs each function call it makes (`thought_signature`), and rejects a request (HTTP 400) when a function call *in the current turn* has no signature. That happens when another model made the call and Gemini is asked to continue the turn. Google documents a dummy value, `skip_thought_signature_validator`, that a client may send for calls Gemini didn't make; RubyLLM's native Gemini provider sends it itself.
   - **Why it isn't needed.** Failover happens only before a turn's first chunk, so Gemini never continues another model's round. A new turn is fine, because Gemini checks only the current turn. The one remaining case is a Retry of a failed turn whose tools ran on another model, after the route moved to Gemini through its OpenAI-compatible API. That gets an error with Retry, rather than Sure code to forge signatures.
   - **If it turns out to matter,** PR 7's Gemini preset can use RubyLLM's native Gemini protocol, which handles it.
6. **`previous_response_id`: dropped, with a seam left for later.**
   - No user-visible feature is lost. OpenAI endpoints keep the Responses API, and reasoning carries between rounds and turns through encrypted reasoning items. The cost is resending history, which OpenAI's automatic prompt cache prices down.
   - Keeping server-side chaining would mean wrapping RubyLLM's protocol internals.
   - The seam stays: the endpoint's `responses_api` flag becomes the gem's `<slug>_protocol` setting in that endpoint's context (`:responses` or `:chat_completions`), and if #1724 lands, chaining is one `with_provider_options(store: true, previous_response_id:)` per endpoint.
   - Spike D: reasoning carries across a reload (encrypted items replayed), and Kilo's gateway refuses `store` and `previous_response_id` outright. The cost comparison against chaining needs a funded OpenAI key; the question reopens if a measurement shows a loss.
7. **Approvals: in scope.** The default is that destructive tools ask (#5708's `annotate :destructive`). A family or user setting comes with PR 7's AI features page. PR 6 has one constant, `Ai::Conversation::APPROVAL_DEFAULT = :destructive`, and no ENV.
8. **A message sent mid-turn joins the running turn** (`steer: true`). Send stays enabled, and a queued bubble can be withdrawn.
9. **Provider deletion is narrowed to the chat paths.** PR 7 deletes the rest.
10. **New from workbench and the gem:**
    - **Unanswered-message recovery.** There's no transactional enqueue, so the reaper also re-enqueues chats whose last message is from the user, older than 1 minute, with no claim.
    - **Empty-answer guard.** A reasoning model that spends its whole output budget leaves no text; that becomes `reply_error` with the finish reason.
    - **Throttled broadcasts.**
    - **No private gem API so far.** If one is needed, it goes in `Ai::RubyLlmInternals` with a contract test.
    - **Cancel denies pending approvals.**

**Kept from the redesign:**
- failover at the start of a turn only, with no gem `fallbacks`;
- no `ask_later` durable agents;
- Sure renders the prompt;
- the turn deadline;
- served-daily usage once per turn;
- OpenClaw's real headers, with the session per chat.

**Not taken from workbench:**
- Run/Attempt rows;
- the drift check (steering makes drift intended);
- the second lease;
- Solid Queue;
- per-project tool policy;
- unscoped controllers.

## Simplifications and improvements

**Models: one way to do each thing.**
- **One `Message` model with the gem's `role`; STI goes.** The gem creates rows itself (placeholders, tool results, system instructions) and knows nothing of `type`. Keeping STI would mean a `type` callback mirroring `role`, which is two sources of truth.
  - `UserMessage` and `AssistantMessage` are deleted. Partials render by role (`messages/_user`, `messages/_assistant`).
  - The API keeps its `type` strings, built in one jbuilder helper (`"#{role}_message"`).
- **`messages.status` and the pending bubble go.** The gem owns the assistant row from the first request, so pending, `claim!`, `started!`, `waited!` and the conditional-update race code go. The waiting indicator renders while `chat.running?`, with the gate's "waiting for the model; 1 task ahead" text from 4c. A Stopped reply is the gem's `Message#cancelled?`, so §12's "cancelled on Message status" isn't needed.
- **The server-side watchdog goes:** `report_timeout`, `handle_undelivered_response!`, `capture_undelivered_response!`, `in_line?` and the age floors. Claims, the reaper and `reply_error` replace them, and the JS keeps only the "still waiting" text.
- **`chats.error` jsonb and its classify and payload code (~70 lines) become the gem's `reply_error` string.** Sure writes it from `Ai::Error` classes through I18n (no credit, unauthorized, rate limited, too long, failed). The API's `error` reads it.
- **Dead columns are dropped:**
  - `chats.instructions` and `latest_assistant_response_id`;
  - `messages.debug`, `provider_id` and `reasoning`;
  - `Chat::Debuggable`'s deep ENV read (`AI_DEBUG_MODE`). Tool calls show in a collapsed "Used get_accounts, get_categories" disclosure for everyone.
- **The `ToolCall` and `ToolCall::Function` models and the `tool_calls` table are replaced** by the gem's `ruby_llm_tool_calls`.
- **`Assistant::Configurable` (184 lines) becomes `app/prompts/chat_system.txt.erb`,** word for word under a byte-equality test, plus `Chat#prompt_locals` (about 40 lines).

**RESTful controllers, thin:**
- `resource :response, only: %i[create destroy], module: :chats`: Retry is `POST`, Stop is `DELETE`. This replaces the `chats#retry` member route and `messages#report_timeout`.
- `resources :answers, only: :create, module: :chats` for approvals.
- `resources :queued_messages, only: :destroy, module: :chats` to withdraw a queued bubble.
- The API keeps `/messages/retry`, routed to the same `Chat#retry!`.

**One job, one driver, one wrapper:**
- `ChatResponseJob.perform_later(chat)` replaces `AssistantResponseJob(message, pending)`, following the gem's convention.
- `Ai::Conversation` (a PORO) is the only driver. `SureTool` is the only tool wrapper.
- `Chat#ask(content, user:)`: the gem's `ask_later` plus enqueuing the job. `Chat.start!` gets shorter.

**One instrumentation path.** Chat's direct `llm_usages` writes and `LangfuseTraceable` go; chat goes through `UsageSubscriber` and the Langfuse subscriber like every other feature.

**Behaviour tests at the right level.** Tests stub the provider with the gem's `RubyLLM::TestHelper` inside the real loop, instead of mocha'd provider parsers. About 2,000 lines of parser and formatter tests go. The new tests read as usage examples.

**What users see improve:**
- Stop;
- a queued bubble joining the running turn;
- Approve/Deny for destructive tools;
- Retry that repairs a failed turn without running tools twice;
- the API retry fixed;
- the model's real reasoning (`thinking_text`) shown in the existing collapsed "reasoning" disclosure, which today is never filled;
- a byte-stable replay, so local chats hit llama.cpp's prompt cache (faster cold turns);
- an OpenClaw session per chat;
- a clear message when a reasoning model runs out of output budget.

## Migrations

Five migrations, all in 6a. Timestamps are set at build time, after `20261203000000`. Each runs in its own transaction. They're never run automatically; the upgrade note says to stop workers first, so no claims are held, and to back up.

**M1 `CreateRubyLlmRecords`** (structural, reversible). Uses the gem's 2.2.3 install template with `id: :uuid` and uuid polymorphic references.
- **`ruby_llm_models`:** `model_id`, `name`, `provider`, `family`, `context_window`, `max_output_tokens`, `modalities`/`capabilities`/`pricing`/`metadata` jsonb, timestamps. Unique on `[provider, model_id]`.
- **`ruby_llm_tool_calls`:** `message` (polymorphic, not null), `result` (polymorphic), `tool_call_id` (not null), `provider_call_id`, `namespace`, `name`, `thought_signature`, `approval`, `remote` (default false), `claimed_until`, `arguments` jsonb (default `{}`), `mcp_state`/`mcp_result` jsonb. Indexes as in the template, with one exception: **unique on `[message_type, message_id, tool_call_id]`, not on `tool_call_id` globally.** Spike A confirmed the gem only looks ids up within a chat (`chat_tool_calls.where(tool_call_id:)`).
- **`ruby_llm_usages`:** the template's columns, with polymorphic `chat`/`message`/`owner` and the `operation`/`status` check constraints copied as literal lists from 2.2.3. The gem-bump checklist in `ai-pipeline.md` says to re-run `ruby_llm:upgrade` and compare the lists.
- **`ruby_llm_queued_messages`:** `chat` (polymorphic, not null), `sender` (polymorphic), `content`, `steer` (default true).
- **Not created:** `ruby_llm_mcp_credentials`, `ruby_llm_chat_files`, `ruby_llm_batches`, `ruby_llm_provider_files`. Nothing reads them, and the provider-files table would switch on the gem's Active Storage `after_destroy` hook.

**M2 `AddRubyLlmColumnsToChatsAndMessages`** (structural, reversible).
- **`chats`:**
  - `ruby_llm_model_id` (uuid FK, **nullable**). The router picks the model each turn, so the column records the last model used, and a chat that was never answered has none.
  - `cancelled` (boolean, not null, default false), `claim_token` (string), `claimed_until` (datetime), `reply_error` (string).
  - A partial index on `claimed_until` where `claim_token IS NOT NULL`, for `Chat.interrupted` and the reaper.
- **`messages`:**
  - `role` (string, nullable until M3);
  - `cache_until_here` (boolean, not null, default false), `cache_ttl`, `thinking_text`, `thinking_signature`;
  - `citations`, `server_tool_calls`, `raw_content`, `raw_reasoning` (jsonb);
  - `phase`, `continuation` (text), `finish_reason`.
  - **Index `[chat_id, created_at]`,** replacing `index_messages_on_chat_id`, because both Sure and the gem order by `created_at, id`.
- **Ids stay random uuids** (`gen_random_uuid()`): every gem lookup orders by `created_at, id` first (spike A).

**M3 `MoveChatHistoryToRubyLlm`** (data, SQL in batches of 1,000 chats, `down` raises `IrreversibleMigration`).
1. **Roles:** `messages.role` becomes `user` for `UserMessage` and `assistant` for `AssistantMessage`.
2. **Unfinished replies:**
   - pending assistant rows (blank bubbles) are deleted;
   - failed rows with no tool calls are deleted, and their text goes to the chat's `reply_error` when it's the last message;
   - failed rows with tool calls are kept, because their tools ran (#5711's rule).
3. **Tool rounds.** Each assistant message with Sure `tool_calls` is split into the shape the gem replays:
   - the assistant row keeps the calls and gets `content: NULL`;
   - for each call, a `ruby_llm_tool_calls` row: `tool_call_id` from `provider_call_id`, else `provider_id`; `name`, `arguments` and `thought_signature` from `extra_content→google→thought_signature`;
   - one `role: tool` message per call, with `content` set to the stored `function_result` as text, linked through `result`;
   - a final assistant row with the original text and `ai_model`.

   `created_at` values are spaced by microseconds so the order holds, and a round's results follow its calls' `provider_call_id` order (the calls of a merged round share one `created_at`). Today's rounds are already merged into one message (#4121), so old chats replay as a single round. Their first turn after the upgrade misses the prompt cache once.
4. **Registry:** one `ruby_llm_models` row per distinct model in `Ai::Config` (built through `Ai::ModelRegistry.sync!`, also run at boot, which then calls `RubyLLM.models.load_from_store` so local models resolve without `assume_model_exists`). The table must never be empty: when it is, the first chat copies RubyLLM's whole bundled catalog into it (about 2,000 rows, spike A). Each chat's `ruby_llm_model_id` comes from its last assistant `ai_model`.
5. **Errors:** `chats.reply_error` is set from `error→message` where `error` is present.
6. **Counts and checks** are logged: messages before and after, tool calls moved, chats with errors. Spike A: 10,000 messages in 2,500 chats move in 4.4 s, and all five migrations take 7.3 s.

**M4 `RequireMessageRole`** (structural, reversible): `messages.role` set NOT NULL, with a check constraint `role IN ('system','user','assistant','tool')`.

**M5 `RemoveLegacyChatColumns`** (structural; `down` restores the columns, empty):
- drops `tool_calls`;
- drops `messages.type`, `status`, `debug`, `provider_id` and `reasoning`;
- drops `chats.error`, `instructions` and `latest_assistant_response_id`.

It runs in the same PR: there are no shims, and the upgrade note says the drop happens.

**After the migrations:**
- fixtures `chats.yml` and `messages.yml` are rewritten, and `ruby_llm_tool_calls.yml` added;
- rswag is regenerated if the API schema text changes (the field set doesn't);
- `ruby_llm_setup_test`, the initializer comment and `ai-pipeline.md` say the new rule: the tables are created for chat, `llm_usages` is the display store, and generations don't write the ledger (if spike A confirms).

## Spikes before building

All spikes run on throwaway branch `spike/chat-pr6`, in worktree `~/src/sure-ai-chat-spike`, off `feat/ai-document-reading` (#6087, `a771deaad`). The branch is never merged. Tests are under `test/spike/`; live cases are opt-in and recorded. The timebox is about 8 working days.

The result is `chat-storage-spike-report.md` part 2, the rewrite of §8.4, and upstream issues or PRs where they're needed.

**A. Sure's real tables (2 days). Done 2026-12-03** on seeded legacy data (19 tests on the local spike branch; the table goes into the report's part 2). Every case below passed except where noted: the uuid ordering bug isn't real (no v7 ids, patch or upstream PR); new are the catalog copy into an empty model table, the gem's default model on a chat saved before it has one, and the Responses API default on local bases. Whether local servers reuse tool-call ids, and the API contract and Dig in on migrated chats, move to spike D and 6a.
1. **Fit with Sure's models:**
   - `acts_as_chat` with `belongs_to :user`, owner set to the family;
   - `acts_as_message` with no STI;
   - uuid polymorphic columns;
   - scoped `tool_call_id` uniqueness;
   - whether local servers reuse ids.
2. **Uuid ordering:**
   - demonstrate the `order(:id).last` bug;
   - verify the v7 ids and the internals patch;
   - open the upstream PR.
3. **Backfill:**
   - row counts and timing on 10,000 messages;
   - a #3442 seeded chat and a Dig-in chat load and continue;
   - the API output is unchanged for migrated chats.
4. **Ledger:**
   - which calls write rows;
   - whether `Usage.ledger = nil` limits writes to the persisted chat;
   - `NativeContent` stripping after a reload.
5. **Registry:**
   - rows for local models not in the gem's registry (`assume_model_exists`);
   - a registry refresh keeps Sure's rows (#1670);
   - `with_model` when the route changes between turns.

**B. Driver and claims (2 days). Done 2026-12-03** (17 offline tests; A and B together pass on 5 seeds). All cases below pass, with these findings:
- **A tool that raises leaves its round open, and the next `complete` runs it again** (#1664). `SureTool` therefore turns every error into a result, and 6a tests that a raising function never runs twice.
- On `ToolRoundLimitError` the gem has already released the claim and written `reply_error`; the driver completes again at once with `choice: :none`, which clears it.
- Another process's cancel is polled at most once a second, at each chunk or step: Stop takes up to a second. Text so far stays; a running tool finishes and keeps its result.
- `Chat.interrupted` finds expired claims only, so the reaper's unanswered-message query is needed.
- `RunClaims.process_exits_by` is public: the Sidekiq initializer calls it on `:shutdown` with Sidekiq's timeout, which covers what Solid Queue gets built in.
- Tool threads inherit Fiber storage, so the capsule and lane follow without `SureTool` carrying them.
- Jobs run under the query cache: Sure reads `chat.running?`, never `claimed_until` through `find`.
- The gem renames a tool-call id a server reuses within a chat (spike A's open question).
- The heartbeat during a gate wait longer than 15 s, and `around_claim_renewal`, move to spike D's live gate case.

1. Re-run the 8 storage cases on 2.2.3, plus the #1664 raising-tool case.
2. Plan case 1: two drivers on one chat, `step` against `complete`.
3. Plan case 2: the round cap, then `choice: :none`, and the claim's handover between the two.
4. Plan case 3: the deadline through `cancel` mid-stream. A running tool finishes and keeps its result.
5. Plan case 4: `Ai::Error::Preempted` mid-stream:
   - the placeholder is cleaned up;
   - no tool runs twice;
   - `around_claim_renewal` and the heartbeat keep the claim while the job waits at the gate.
6. **Sidekiq:** a quiet and shutdown hook releases claims. A killed worker's chat is found by `Chat.interrupted` and resumed by the reaper, and an unanswered message with no claim is recovered.
7. **Capsule:** tool threads (`concurrency: :threads`) inherit `Fiber[:ai_capsule]` and the lane. If they don't, `SureTool` carries the lane.

**C. History and bytes (1.5 days). Offline part done 2026-12-03** (6 tests):
- The byte prefix holds across a reload, tool round included (#5078).
- #1832 is real: a Hash tool result goes out as `Tom \u0026 Jerry`. `SureTool` returns `JSON.generate(result)`, which goes out as written.
- llama.cpp's overflow message becomes `ContextLengthExceededError` and the "too long" `reply_error`.
- `with_context_budget` trims tool results only; turn-dropping stays (see the review, item 4).
- The 4k Ollama and llama.cpp runs, and `with_compaction` (provider-side only), move to spike D.

1. Plan case 5: a model switch between turns:
   - another provider;
   - another model;
   - the same model id on two endpoints, which tests the provider-slug-per-endpoint idea.
2. Plan case 6: `with_context_budget` and `with_compaction` on a 4k-context Ollama model (#4864) and on llama.cpp; the overflow `reply_error`.
3. Plan case 7: #5078's prefix test through a reload between turns, with tool output whose keys aren't sorted. Also check #1832's escaping.

**D. Transports, live (1.5 days, recorded). Done 2026-12-03** (llama.cpp, Kilo free, Haiku 4.5 and `gpt-5-mini` through Kilo, OpenClaw on sure-dev):
- A streamed tool round, a reload and a second turn pass on chat completions and on RubyLLM's Anthropic protocol. Two calls in one response pass. The gem gives each tool call its own uuid and keeps the server's id in `provider_call_id`, so servers reusing ids can't collide.
- Live tests must call `WebMock.disable!` and turn VCR off: WebMock buffers a whole response even with `allow_net_connect!`, so nothing streams and a cancel can't land. 6a's live and e2e tests do the same.
- Stop lands 0.4 s after the request on llama.cpp, the text so far stays, and the server's slot frees at once. The heartbeat renews `claimed_until` every 15 s on a long reply.
- A reasoning model that spends its output budget gets `content: nil`, `finish_reason: max_tokens` and no `reply_error`: the empty-answer guard is needed.
- Responses API: every request is `store: false`, and encrypted reasoning is saved and replayed after a reload. Kilo refuses `store` and `previous_response_id`, which confirms dropping chaining. The cost comparison against chaining needs a funded OpenAI key and wasn't run; 6a's description says so.
- OpenClaw: the agent-mode headers and a session per chat work, and the answer comes from Sure's MCP tools. Its responses carry no `usage`, so the turn is counted with no tokens. **The first turn on a new session took 290–523 s** on llama.cpp (a second took 12.5 s), so 6d's deadline and waiting text allow for a slow first run.
- The gate interrupt closes the stream like a cancel; the real `Ai::Sequencer` interrupt is tested with 6a's driver.

1. `converse` with tools and streaming on the compatible transport: llama.cpp, OpenRouter free, Kilo.
2. The same on the Anthropic transport. Needs a funded key, or is recorded.
3. The Responses API with `store: false`: reasoning continuity and per-turn tokens against today's `previous_response_id`. If there's no OpenAI key, this is stated in 6a's description.
4. OpenClaw agent mode:
   - the `x-openclaw-*` headers;
   - the session per chat;
   - zero-usage chunks;
   - the deadline on a slow first run.
5. The gate interrupt on llama.cpp with a persisted chat, live.

**E. UI prototype (1 day). Done 2026-12-03** (3 system tests in headless Chromium, 7 screenshots for the report):
- **Gem bug: refreshes never arrive.** `MessageBroadcasting` calls `broadcast_refresh_to chat, request_id: nil`; turbo-rails 2.0.16's model method takes no keywords, so the hash becomes part of the stream name. Appends and replaces still work, but the waiting indicator, Stop, the queued bubble and `reply_error` never draw. turbo-rails 2.0.21 added the keyword, and with 2.0.23 every case passes with no override, but 6a doesn't need the bump: it turns the gem's broadcasts off and sends each message's partial itself, because a page refresh never reaches the chat in the permanent sidebar frame. turbo-rails stays at 2.0.16. Filed as crmne/ruby_llm#1923.
- A refresh during a stream wipes the streamed text unless the gem's `chat-message` Stimulus controller is on the page. 6a sends no refresh, so it doesn't use that controller.
- Stop keeps the text so far, marked Stopped, but a message queued during the reply is then answered anyway, so 6b's Stop also withdraws queued messages.
- A refresh closes an open reasoning disclosure; it gets a stable id and `data-turbo-permanent`.
- A call waiting for approval shows "Wants to use", not "Used".
- The gem broadcasts one append per chunk; `Ai::Conversation`'s chunk block throttles them to one per ~100 ms.
- Not covered: the gate status text in the waiting indicator (needs the real driver), mobile and dark-mode layouts.

- the gem's `broadcasts:` with Sure's partials, throttled;
- the waiting indicator from `running?` and the gate status;
- a queued bubble;
- an approval card;
- Stop;
- the reasoning disclosure.

Screenshots go into the report. Throwaway code.

**Exit criteria:**
- every case has a result;
- §8.4's driver and `History` text are rewritten;
- upstream issues and PRs are filed;
- the RubyLLM version for 6a is chosen: 2.2.3 or the next release, which carries #1759, #1824 and #1789, needed for 6b and 6c.

## Target design (6a unless noted)

- **`Chat`.** `acts_as_chat owner: :family` (through the user); the gem's `has_many :messages` already orders by `created_at, id`. `Chat.start!` builds the chat with the routed model (`Chat.new(...).with_model(...)`), since a chat saved without one gets RubyLLM's default model. `assume_model_exists` isn't stored, so the driver sets the model before every turn. Methods: `#ask`, `#retry!`, `#stop!` (6b) and `#prompt_locals`.
- **`Message`.** `acts_as_message broadcasts: false`: each message appends, replaces and removes its own partial, and `Chat#broadcast_status` redraws the status line (the gem's refreshes don't reach the sidebar frame). `scope :visible, -> { where(role: %w[user assistant]).where.not(content: [nil, ""]) }` for views and the API.
- **`Ai::Conversation#respond(chat, user:)`.** Runs in `ChatResponseJob` on `ai_interactive`, in the `ai_chat` capsule. Each turn:
  1. `Ai::Router#resolve(:chat)`;
  2. the endpoint's provider slug and context, which carry the gate;
  3. `with_model` on the record;
  4. instructions from `Ai::Prompt`;
  5. tools from `SureTool.wrap(Assistant.function_classes(user))`;
  6. the context budget;
  7. `complete` under the round cap, the deadline timer and `choice: :none`;
  8. records the route, `converse.ai`, served-daily usage and the empty-answer guard.

  Failover happens only on an error before the first chunk. The job discards `RubyLLM::CancelledError` and re-enqueues when `chat.running?`.
- **`Ai::Conversation::ChatAgent < RubyLLM::Agent`.** `chat_class Chat`, `tool_options concurrency: :threads`, and no model, instructions or fallbacks of its own.
- **`Ai::Conversation::SureTool`.** Calls each function through `FunctionToolCaller`, so a tool's errors are still Sure's data, and never raises: an error RubyLLM sees leaves the round open and the tool runs again (spike B). `requires_approval` comes from the policy (6c).
- **Transports.** `converse` on `Compatible` (with agent mode in 6d) and on `Anthropic`. Each endpoint's provider is registered at boot from `Ai::Config`.
- **`ChatResumeJob`** (built in 6a, beside `ChatResponseJob`; the plan first called it `Ai::Conversation::ResumeJob`). Runs every minute from sidekiq-cron (`config/schedule.yml`), recovering `Chat.interrupted` and unanswered chats. No Sidekiq `:shutdown` hook: a job stopped at the shutdown timeout lets go of its claim and is requeued (tested), so `RunClaims.process_exits_by` isn't called.
- **Instrumentation.** `UsageSubscriber` with `operation: chat` unchanged, and the Langfuse subscriber with the session set to the chat id.

## Delivery: PR 6 continues stack #5504

The PRs stack linearly above #6087 (`feat/ai-document-reading`) in GitHub stack #5504: **#6087 → 6a → 6b → 6d → 6e**. 6c is not in the stack: it needs #5708, so it follows on `main` as #6574. 6f (the prompt move) can go in anywhere after 6a; 6g (chat retention) after 6e.

Each PR follows the stack's rules:
- branch `feat/ai-chat-*`, with a worktree at `~/src/sure-ai-chat-*`;
- merges only, never a rebase; no force-push, and nothing pushed to `main`;
- updates merged up the chain;
- landing into `refactor/ai-plumbing` needs a reviewer's approval and @josh-sanders's go-ahead;
- English and German strings only;
- a reviewer guide;
- a "Still on old code" section;
- `pipelock:ignore` tags moved with their lines;
- no prompt changes.

**6a. Chat runs on RubyLLM** (`feat/ai-chat-ruby-llm`; about 2,900 added and about 5,500 deleted, including tests).
- **Adds:**
  - M1–M5, `Ai::ModelRegistry` and the ledger rule;
  - one `Message` with role partials;
  - `Ai::Conversation`, `ChatAgent` and `SureTool`;
  - `converse` on `Compatible` and `Anthropic`, with a provider slug per endpoint;
  - `ChatResponseJob`, the reaper and the Sidekiq hooks;
  - streamed text throttled to 10 updates a second, through Sure's own partials (no turbo-rails bump, no `chat-message` controller);
  - `reply_error`;
  - the reasoning disclosure from `thinking_text`;
  - the prompt ERB under its byte-equality test;
  - Retry as `POST chats/:id/response`, repairing a failed turn;
  - the eval `ChatRunner` on `converse`.
  - added 2026-12-17, built in #6201:
    - the model and endpoint that wrote each answer, and the one it switched from, stored on the
      message and shown under it (§5.4);
    - the `Sure/AiClientConstruction` cop and `ai_local_engines_test` (§17).
- **Deletes:**
  - Responder, Builtin, Provided and Base (HistoryTrimmer's turn grouping moves into `Ai::Conversation`);
  - `UserMessage`, `AssistantMessage`, `ToolCall` and `ToolCall::Function`;
  - the provider chat paths and chat's `LangfuseTraceable` use;
  - `Sequencer.hold_for_chat`;
  - the watchdog server path and `report_timeout`;
  - `Chat.default_model` and `get_model_provider`;
  - `Chat::Debuggable`.
- **Tests:**
  - conversation bounds;
  - one turn per chat;
  - the byte-prefix replay;
  - the model-switch strip;
  - migration backfill;
  - the mobile API contract;
  - `ai_lane` and `ai_nested_call` updated.

**6b. Stop, Retry and messages sent mid-turn** (`feat/ai-chat-stop`; about 1,300 added).
- `DELETE chats/:id/response` calls `chat.cancel`: the text so far stays, shown as Stopped, and a running tool finishes. Queued messages are withdrawn too, and their text goes back into the composer.
- Steering, with the queued bubble and `queued_messages#destroy`.
- The API retry is fixed: 202 once the retry is queued, 422 when no reply failed. It can't return the new reply, which a job writes after the response; a client polls the chat, as for a new message. The documented response is unchanged.
- #5711's cases that still apply are ported (the Retry and new-message cases after a failed tool turn, several rounds, a broken stream, a second retry, and the trimmed window); its migration, formatter, Responses-chain and watchdog tests went with the code they covered. #5948's too, if it has merged.
- en and de strings.

**6d. The external assistant and chat's entry points** (`feat/ai-chat-external`; about 1,500 added).
- The agent mode on `Compatible`: `x-openclaw-agent-id` and `x-openclaw-session-key`, with the session per chat. Its deadline allows for a slow first run on a new session (minutes on local models), and a reply with no `usage` counts the turn with no tokens.
- The router's allowed-emails rule.
- Deletes `Assistant::External` and its Client, and `Sequencer.external_chat`/`chat_endpoint`. `ModelCatalog` stays until PR 7.
- The `mcp_only` line in `Ai::Consent`.
- `requires_ai :chat` on every entry point: chats, messages, the response controller, the API, Dig in, bills review, reservations.
- Retires the chat parts of `User#ai_available?`.
- Empties both allowlists.

**6c. Ask before a destructive change** (#6574, its own PR on `main` once the stack and #5708 have landed; about 1,400 added). Meanwhile 6a runs a round's tools one at a time, and 6c brings back parallel reads by giving every tool that writes RubyLLM's `exclusive` flag.
- `requires_approval` from `annotate :destructive` and `APPROVAL_DEFAULT`.
- An Approve/Deny card from DS components over `pending_questions`, with "Always allow in this chat" (`remember: true`).
- `Chats::AnswersController#create`: `answer`/`decline`, then the job is enqueued.
- Stop denies pending approvals.
- The API shows a pending approval read-only (Minitest and rswag documentation).
- **Parallel reads come back.** 6a now runs a round's calls one at a time, in the model's order (2026-12-17). 6c turns `concurrency: :threads` back on and gives every tool that isn't `:read_only` RubyLLM's `exclusive` flag, so reads run together and a write waits for the calls before it and holds back the ones after it (workbench comparison, R11).
- Tests: a double click, a deny, a cancel while waiting, and a round with two writes that run in order.

**6e. Stop shows at once; OpenClaw gets only new messages** (`feat/ai-chat-stop-cut`; stacked on 6d). Not in the first plan: live tests of 6d on sure-dev found two problems.
- **Stop and the deadline waited for the next chunk.** RubyLLM checks for a cancel only at checkpoints (a chunk, a retry, a tool waiting), and OpenClaw is silent for up to a minute while it runs Sure's tools (a local model reading a long prompt is the same), so a Stop took effect 28–31 s after the click.
- **OpenClaw was sent the whole chat every turn.** It keeps each chat in a session of its own and puts what it's sent ahead of the new message, so every turn stored the earlier ones again, and after a Stop it saw Sure's cut-off text beside its own record of the run.
- **Change (narrowed 2026-12-14):**
  - Stop follows RubyLLM's checkpoints. The maintainer declined crmne/ruby_llm#1965: stopping a blocked read ties RubyLLM to each HTTP adapter, and providers keep generating after a disconnect anyway. A Stop shows "Stopping ..." at once, like Claude Code, while text already streaming keeps showing. The Stopped message replaces it when the turn lets go at the next chunk (whose text RubyLLM neither shows nor keeps) or at the read timeout. The deadline shows the same "Stopping ..." and then its own message (user calls 2026-12-14: show the truth, with no cap on how long "Stopping" lasts).
  - Cutting the socket at once (`Ai::Transport::Cutoff`) moved to 7b, only under **Local chat first**: one local model server, where a disconnect frees the model and the gate already cuts sockets.
  - OpenClaw gets only the messages after its last reply, normally just the new one.
  - The Stopped and timed-out messages say an action already started may still finish, for every assistant (en and de).
- **Tests:** against a real socket, a Stop while OpenClaw is silent shows at once and the turn ends at the next chunk without its text; the messages OpenClaw is sent.

**6f. Move chat's prompt to `app/prompts/chat_system/`** (`feat/ai-chat-prompt`; about 250 added; no dependency on 6b, 6c or 6d, so it can follow 6a at any point).
6a left the prompt in `Assistant::Configurable` so that PR changes the driver and nothing the model reads. 6f moves it, with no change to the bytes sent.
- **Files:** `app/prompts/chat_system/instructions.txt.erb` (the static text, today's `STATIC_INSTRUCTIONS`) and the session context beside it, found by `Ai::Prompt` like every other feature's prompt. The folder convention applies, not a flat `chat_system.txt.erb`. The intro prompt for a new household moves the same way.
- **Values:** `Chat#prompt_locals` returns the date, currency, date format and the accounts and categories blocks. The roster limits and the small-context collapse stay in Ruby; the ERB only places them.
- **Override:** a family's `chat_system` override still replaces the static text only, and the session context is appended after it, so an override doesn't drop the date and currency. `Ai::Prompt::OVERRIDES` gets `chat:` for this key, with the split kept.
- **One source:** `Assistant::Configurable::STATIC_INSTRUCTIONS` goes, with its three readers (`config_for`, `Family::AiPromptable`'s default, `Eval::Runners::ChatRunner`).
- **Gains:** a locale variant and a route-named prompt for chat, and a shadow comparison that records which prompt ran.
- **Tests:** a byte-equality test against today's output for a family with accounts and categories, one with none, a large family and a small window, and the new-household intro; an override; a locale file.
- **Check:** an eval run on a local model and on a hosted one before it lands, since the prompt's prefix is what a server's cache keys on. No prompt change in the same PR.

**6g. Delete chats older than an admin-set age** (`feat/ai-chat-retention`; about 150 added plus tests; after 6e, since it deletes 6a's tables' rows and must not delete a chat Stop or the deadline still holds).
Nothing deletes chats today: they go only when a person deletes one or `InactiveFamilyCleanerJob` deletes the family, and `WeeklyCleanup::ChatCreator` adds one a week per admin of a preview-enabled family. `ChatResumeJob` checks every idle chat each minute, so its work grows with every chat ever kept.
- **Setting:** `Setting.chat_retention_days`, default 0, which keeps every chat. The instance admin sets it on the self-hosting page (en and de).
- **Job:** `ChatCleanerJob`, daily from `config/schedule.yml` on `scheduled`, beside `SessionCleanerJob` and `DebugLogCleanupJob`; not part of `WeeklyCleanupJob`, which writes a report for preview families and would tie deletion to the preview flag.
- **Age:** a chat's age is its last message's `created_at`, or its own when it has none, so a long-running chat still in use stays.
- **Kept:** a chat that holds a claim or has a queued message.
- **Deleted with a chat:** its messages, tool calls, queued messages and `ruby_llm_usages` rows, in batches and without each message's Turbo broadcast. `llm_usages`, the store Sure shows, stays, so cost history is kept; `users.last_viewed_chat_id` is nullified.
- **Not a replacement for bounding `ChatResumeJob`:** with the default of 0 nothing is deleted, so that job's scan still needs a lower time bound of its own.
- **Tests:** 0 deletes nothing; a chat past the age goes with its rows; a recent message keeps an old chat; a chat with a claim or a queued message stays; `llm_usages` survive; the setting on the hostings page.

## Verification

- **Spikes:** `bin/rails test test/spike` offline, plus recorded live cases and the report's tables.
- **Each PR:**
  - focused tests, then the full `bin/rails test` (`POSTGRES_DB=sure_land_test PARALLEL_WORKERS=4 TZ=UTC`);
  - `test/system/chats_test.rb` and `test/e2e/ai/chat_system_test.rb`;
  - RuboCop, ERB lint, Biome, Brakeman;
  - rswag regenerated when the API changes;
  - M1–M5 run up and down (M3 and M5 up only) on a copy of the dev pod's data;
  - CI green, with each push a fast-forward.
- **Live, on sure-dev:**
  - a tool round on llama.cpp and on OpenRouter free;
  - Stop mid-stream;
  - a second message mid-turn;
  - approving `delete_transaction`;
  - an OpenClaw turn;
  - the mobile app reading a migrated chat.
