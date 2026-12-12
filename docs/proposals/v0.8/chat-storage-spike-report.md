# Chat-storage spike report (RubyLLM 2.2's persisted chat, part 5)

**Companion to:** [`rubyllm-spike-report.md`](rubyllm-spike-report.md) (the PR 1 spike; its "One turn per chat" section is the 2.1.1 side of this question), [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) (the plan, §19 item 5 and §20) and [`rubyllm-spike-prompt.md`](rubyllm-spike-prompt.md)
**Evidence:** branch [`spike/chat-storage`](https://github.com/josh-sanders/sure/tree/spike/chat-storage) @ [`94c02b4cd`](https://github.com/josh-sanders/sure/commit/94c02b4cd). It is never merged. All files below are on that branch: `db/migrate/20261112000000_create_ruby_llm_persistence_spike.rb`, `db/migrate/20261112000100_create_spike_writes.rb`, `app/models/spike_chat.rb`, `app/models/spike_message.rb`, `app/models/spike_write.rb`, `test/spike/chat_storage_spike_test.rb`. Tests replay with no keys and no network (`RubyLLM::TestHelper` stubs the provider replies; the stub sits inside the gem's real conversation loop, so persistence, claims, approvals, the queue and cancellation all behave as they do in production).
**Status:** a recommendation with its evidence, not a decision (part 1). Part 2, at the end, is PR 6's spikes on Sure's real tables. What PR 6 ships is the maintainers' call. Calls made during the spike itself are marked as such. This file records what RubyLLM 2.2.0 does on the merged 2f stack; nothing here re-opens the 2.2 adoption (already called by @josh-sanders in the PR 1 spike, shipped on 2f by PR #4892).

## Where delivery item 5 stands, and what this report closes

Item 5 of the delivery plan had four parts:

1. **The version bump** — 2.1.1 → 2.2.0, Gemfile `~> 2.2`. Done, on PR #4892 (`28cd75e61`), merged into the 2f stack.
2. **The recorded tests replayed, the live ones recorded again** — done on 2f; CI green there, 16,094 runs, 0 AI-related failures, and the kilo / OpenRouter cassettes re-recorded.
3. **Jev on OpenRouter working again (#1264)** — done on 2f: `Ai::LegacyEnvConfig::Jev` accepts `…/alpha/decisions`, `parallel/decisions-fast:free` verified live (STARBUCKS → Coffee Shops 0.67, PAYROLL → Salary 0.99) and recorded.
4. **The chat-storage spike** — this report. Its result decides whether PR 6 stores chat on RubyLLM's persisted tables or on Sure's own claim (§8.4).

## The question

The PR 1 spike answered, on 2.1.1 and with Sure's code, the questions §8.4 turned into columns on `chats` (`claim_token`, `claimed_until`) and a renewal discipline ("One turn per chat", `chat_claim_test`). RubyLLM 2.2 ships "One Process at a Time" on its own Rails persistence instead. The four cases that came out of the 2.1.1 spike, and the plan's item 5 names them, are:

1. **Two Retry requests at the same moment** — both passed `retry_last_message!`'s check; the turn ran twice and the write tool wrote twice.
2. **A turn whose claim lapsed mid-call** (worker hung), another took over — with renewal before every tool run, one write; without, two.
3. **A message sent while a turn runs** — a second turn started at once on the same history.
4. **An approval clicked twice** — not covered by Sure's own claim at all; two resumes of the same tool.

This spike runs those four cases, plus three more, against **RubyLLM 2.2.0's persisted chat** (`acts_as_chat` / `acts_as_message`), minimized to what the claims need: a `SpikeChat` and `SpikeMessage` seeded from the gem's install templates, the gem's claim machinery untouched, a stubbed provider, and a `SpikeWriteTool` whose every call inserts a row — the row is the answer to "did the tool run twice?".

## Setup

- Branch `spike/chat-storage` @ `94c02b4cd`, based on `feat/ai-2f-review` @ `ad71c5e4a`, with RubyLLM **2.2.0** — the same version PR #4892 ships.
- Tables created by the migration follow the gem's install templates verbatim, trimmed to what the claims use: `ruby_llm_models` (the registry `acts_as_chat` belongs to), `spike_chats` (+ `cancelled`, `claim_token`, `claimed_until`), `spike_messages` (+ the persisted-reply columns), `ruby_llm_tool_calls` (+ `approval`, `claimed_until`), `ruby_llm_usages`, `ruby_llm_queued_messages`, `spike_writes`. The batch, MCP-credential, chat-file and provider-file tables were skipped: nothing in the claim semantics reads them.
- One registry row is seeded per test (`stub-model`, provider `openai`); `RubyLLM.configure { |c| c.openai_api_key = "stub-not-a-real-key" }` satisfies configuration; **no request leaves the process**.
- 8 tests, 26 assertions. Green on the merged 2f stack; the two concurrency tests were run across 12 seeds each (`--seed` 1–12 and 1–10), and the whole file across 3 further seeds.

## Results

| Case | Sure, 2.1.1 (`chat_claim_test`) | RubyLLM 2.2 persisted chat | Evidence |
|---|---|---|---|
| Two jobs race to complete the same chat | Two turns; duplicate write (today) / one turn, one answer (with Sure's claim) | **One turn, one write.** The losing process returns the latest message without calling the model | `chat_storage_spike_test` "two jobs racing to complete: exactly one turn runs" (fresh record per thread; `Thread#value` so a dying thread fails loudly) |
| A retry after the turn finished | Today nothing (after the first Retry) / Two turns on same-moment clicks without the claim; no-op with it handled in Ruby's tables | **No model call at all, ever.** `settled?` → the loop doesn't run; no second answer, no second write | "a retry on an answered chat makes no call and no second tool run" |
| A claim lapsed mid-turn (dead worker), another took over | One write (with renewal before the tool run); two without | **One write.** The expired claim is re-taken by the next run; the run releases the claim on completion, leaving no token behind | "the resumed run after a crashed one takes the claim and writes once" |
| A message sent mid-turn | A second turn at once (visually), with a claim the second re-enqueues and waits | **The message joins the running turn** at its next step (`steer: true`); `steer: false` queues for after the turn; each message joins exactly once | "a queued message sent mid-turn lands at the next step, not in parallel" |
| An approval clicked twice | Not covered by the claim | **One decision, one tool run — even concurrently.** The decision lands on the tool-call row through a conditional update; the second click changes nothing; the tool executes once | "an approval clicked twice is one decision and one tool run" (two threads, same row, `remember: false`) |
| A busy process holds the claim | The other process returned without running | Same, through `exclusively` / `running?` — verified directly | "two jobs complete the same chat: one claims, the other returns without running" |
| A cancellation requested from another process | Not built (Sure has no stop today; §12 designs one) | **The next turn aborts** with `RubyLLM::CancelledError` before any call; a seen-and-consumed request clears itself | "a cancellation requested from another process stops the next turn" |
| The per-attempt ledger | Sure wrote its own recorders | **RubyLLM writes one `ruby_llm_usages` row per attempt** on a persisted chat; a persisted chat cannot opt out of it | "the usage ledger writes rows for each attempt" |

## What the spike found beyond the four cases

Read from `ruby_llm-2.2.0` source, because the behaviors above rest on them:

- **Claims are leases, renewed by a heartbeat thread.** `RunClaims::CLAIM_LEASE = 60` and `CLAIM_RENEWAL = 15` (or a quarter of a shorter `max_run_time`). Renewal stops at the run's deadline, so a hung run counts as crashed and the chat is free. Tool-call rows are claimed individually (`claimed_until` per row), and a call waiting on earlier calls in its round keeps the chat's claim — "one process per tool call" included (`lib/ruby_llm/active_record/run_claims.rb`).
- **A cancelled run cannot be killed mid-request, but it is found.** `ChatCancellation` persists the request on `chats.cancelled`; the run polls at most once per second (`CANCELLATION_POLL_INTERVAL = 1.0`) and raises `CancelledError`. An unstarted turn therefore aborts deterministically (the test). The gem also ships `Chat.interrupted` ("claims held, expiry passed, not cancelled") for a reaper job (the chat UI template includes `ResumeInterruptedChatsJob`); Sure would want one equivalent for chats whose workers died mid-turn.
- **Approvals double as the rendezvous between processes.** `ChatApprovals` reads `approval` on the tool-call row (`pending` / `approved` / `remembered` / `denied`) rather than in-memory state; `decide_persisted_tool_call` is a conditional update (`result_id: nil`, unclaimed row wins or `ActiveRecord::Rollback`); `approve` on a running-or-answered call changes nothing (`lib/ruby_llm/active_record/chat_approvals.rb`, `chat_methods.rb:130`). `remember: true` makes the decision per chat for repeat calls of the same tool.
- **The queue joins exactly once by deletion.** `ChatQueue#take_one` wins by `delete_all == 1` on the row; the message is built inside the same transaction. A crasher puts the row back (`run_around_join` wraps; on failure the queued row survives).
- **Retry on an answered chat is a no-op, not a second turn.** `settled?` means `answered?` and nothing steering; the loop returns the latest message without calling the model (`lib/ruby_llm/chat.rb`, `#complete` / `#settled?`). This differs from Sure's current responder, which always streams.
- **The per-attempt ledger is not optional on a persisted chat.** `ChatRun#record_usage` → `persist_usage_entry` does an unguarded `ruby_llm_usages.create!` inside `Usage.transaction(requires_new: true)`; with the table absent it raises, rescues and logs a warn **per attempt** — so adopting persistence means creating `ruby_llm_usages`, not declining it. (The global `RubyLLM::Accounting::Usage.ledger` store *can* be declined: `ledger_available?` checks the table, and the railtie only sets it `||=`; but that path never runs for a persisted chat.) One insert per attempt is all it costs; Sure keeps `llm_usages` (`call_id` / `status`, §10) as the display store.
- **A run that finds the chat answered has nothing to do — silent rather than failing.** Combined with Sure's pending-bubble model from today (`AssistantMessage` built before the job runs), a Retry would wait forever on a bubble RubyLLM will never answer. The bubble question disappears if RubyLLM owns the streamed assistant row, which it does.

## What it costs to adopt persistence in PR 6

- **Additive changes on Sure's own tables:** `chats` gains `claim_token`, `claimed_until`, `cancelled` and a `ruby_llm_model_id` FK (the registry reference, optional in `acts_as_chat` but NOT NULL in the install template; existing chats backfill from `Ai::Model` rows). `messages` gains the persisted-reply columns (`cache_until_here`, `cache_ttl`, `thinking_text`, `thinking_signature`, `citations`, `server_tool_calls`, `raw_content`, `raw_reasoning`, `phase`, `continuation`, `finish_reason`).
- **New tables:** `ruby_llm_models`, `ruby_llm_tool_calls`, `ruby_llm_queued_messages`, `ruby_llm_usages` (see above). The batch / chat-file / provider-file / MCP-credential tables can wait — none is read by the claims.
- **A model registry to maintain:** `acts_as_chat` belongs to `ruby_llm_models`; PR 6 has to create or find the registry row for each of Sure's routed models (~a sync in the endpoint/model save path plus a backfill, roughly the same size as `Ai::LegacyEnvConfig`'s preset expansion; the probe still checks which model the server actually serves).
- **`messages.provider_state` (§18) goes away.** Gemini's thought signatures ride the gem's own columns (`messages.thinking_text`/`thinking_signature`; tool-call `thought_signature`), so §5.5's drop-on-switch rule reads those instead. `tool_calls.extra_content` (today's home for the same signatures, #4133) migrates into `ruby_llm_tool_calls` in the same PR; the mobile API keeps reading the same `messages` rows (#4421) plus rows that don't exist today but that it never needed.
- **Sure's `Chat` / `Message` become `acts_as_chat` / `acts_as_message`**; the assistant message streams into the same row RubyLLM persists, so PR 6's streaming path changes shape but not the tables Sure owns.
- **`Ai::Conversation` (§8.4) keeps its driver** — round cap, last-round `tool_choice: none`, turn deadline, `cancelled:` — on top of the gem's claims; Sure gives up the `claim_token`/`claimed_until` bookkeeping, the renewal discipline, the double-click approval dance and the cross-process cancel polling, all now upstream's problem, tested by this spike.
- **One cost the PR 1 report already accepted:** `ruby_llm` majors ship fast; Sure pins at PR 9 and names a maintainer then. This spike ran on 2.2.0 as #4892 first pinned it; #4892 now ships 2.2.2. 2.2.1 fixed three things these cases touch: a finished tool's result was deleted when another tool in the round raised, so the tool ran again (crmne/ruby_llm#1664); a reply's save with `touch_chat: true` could deadlock on Postgres (#1655); and an `ask_later` message sent while another process claimed the chat was saved with no reply (#1647). PR 6 should re-run `bin/rails test test/spike` against its own base (2.2.2 or later) before it lands, adding a raising-tool case for #1664.

## What it would cost to stay on Sure's own claim

Per-case additions Sure would have to build and maintain itself: the approval rendezvous (a `pending` decision on the tool call, a conditional update, double-click safety), the cross-process cancel poll, mid-turn steering (or an explicit wait-only rule forever), an `interrupted`-equivalent reaper, and the renewal discipline re-audited whenever the loop gains a new consumption point. The 2.1.1 spike's own finding — a 1-second claim lost on a busy CPU, two writers — required a full-suite re-run to catch; on 2.2.0 the equivalent class of bug is upstream's, and behind this spike's 12-seed stability runs. None of those are large alone; together they are most of "chat", before any of chat's own scope.

## Not tested, and worth keeping straight

- **No live HTTP.** Every reply here is scripted; provider chunk shapes, real SSE delivery, Gemini's signatures across a persisted round trip, and tool streaming are `#4892`'s live-test surface, replayed green on 2f at `d55dc808a`. This spike claims nothing about them.
- **Threads in one process.** The racing test forks two `Thread.new` blocks inside one process (the 2.1.1 spike had the same caveat); two Sidekiq workers or pods are not exercised. The conditional updates on the rows are the actual mechanism, and they do not observe process boundaries.
- **Mid-stream cancel.** The unstarted-turn abort is tested deterministically; a stop requested during a real streamed response lands at the next chunk boundary (the gem polls, at one-second intervals, while streaming) — untested here because there is no stream to interrupt.
- **The `interrupted` scope** is read from source, not run end-to-end; a reaper job for Sure-owned tables has no Sure-side precedent yet.
- **The registry path** is exercised only through the stub (`assume_model_exists` not needed: the seeded row resolves). A misconfigured `Ai::Model` → silent `resolve_model` fallback semantics (`assume_model_exists`) are out of scope.
- **Re-run before PR 6:** this ran on the 2f stack at `ad71c5e4a`. PR 6 should re-run against the merged chain (`main` → … → 2f) with the same command, adding the cases listed under PR 6 in [the plan's section 19](ai-plumbing-redesign.md#19-delivery): Sure's driver shape (`step` versus `complete`) under two processes, the round cap, the deadline, the gate's interrupt, a model switch between turns, where `History`'s rules fit, and the replay prefix test.

## Recommendation

**Adopt RubyLLM 2.2's persistence for chat storage in PR 6** — `acts_as_chat` / `acts_as_message` on Sure's `chats`/`messages`, with `ruby_llm_models`, `ruby_llm_tool_calls`, `ruby_llm_queued_messages` and `ruby_llm_usages`, keeping `llm_usages` as the usage store and Sure's own tables as the mobile API reads them. The four cases the plan named all pass, two of them better than Sure's own claim can express (mid-turn steering; the double-clicked approval), and the two largest recurring risks from the 2.1.1 spike (claim renewal; the approval race) are no longer Sure's code to maintain.

Not a decision: the inventory of Product calls in the register below is for the maintainers. This report should reach PR 6 either way it is made; §8.4's claim paragraph and §18's `provider_state` line are written against PR 1's recommendation and need rewriting once the call lands.

## Decisions register additions

- **Chat storage.** RubyLLM persisted (recommended, evidence above) vs Sure's claim (§8.4 as written). **Recommendation by this spike; the call belongs to the maintainers** (the storage line in §20 was already marked "decides at PR 5"). If the call is "Sure's claim", §8.4 keeps its shape and this report's per-case table is the shopping list for what Sure must then build.
- **Retry semantics.** Sure lets RubyLLM own the assistant row; Retry on an answered chat never re-sends — it shows, or repairs a failed turn. This is a product call (what “Retry” means to a user), with a technical consequence (blank pending bubbles are dead).
- **The `ruby_llm_usages` table.** **Called (option (a)) by @josh-sanders during development of PR #4440:** adopt it as an unavoidable side effect of the persisted chat (per-attempt ledger; table absent → a warn per attempt), keep `llm_usages` as the display store, no backfill, Sure never reads it. Double-writing is one INSERT per attempt, accepted deliberately. A mapping table (`call_id` → attempt) was considered and rejected: the `usage.ruby_llm` event carries no row id, the only linkage passes through messages (chat turns only — generations, embeddings and Jev have none), and the join would couple SurE to the gem's private schema for near-zero benefit.
- **`messages.provider_state`.** Drop from §18; the gem's columns carry the same facts. Keep `messages.route`-style provenance there instead (endpoint/model for "which model answered").

## How to re-run

```
cd sure-chat-storage-spike        # branch spike/chat-storage @ 94c02b4cd
bin/rails db:migrate RAILS_ENV=test
PARALLEL_WORKERS=1 bin/rails test test/spike
```

Expected: 8 runs, 26 assertions, 0 failures.

---

# Part 2: PR 6's spikes on Sure's real tables (2026-12-03)

**Evidence:** branch [`spike/chat-pr6`](https://github.com/josh-sanders/sure/tree/spike/chat-pr6) @ [`08c840363`](https://github.com/josh-sanders/sure/commit/08c840363), off #6087 (`a771deaad`), RubyLLM
2.2.3, never merged. Tests under `test/spike/`: `chat_tables_spike_test.rb` (A, 20 cases),
`chat_driver_spike_test.rb` (B, 17), `chat_history_spike_test.rb` (C, 6),
`chat_live_spike_test.rb` and `chat_responses_spike_test.rb` (D, live, `SPIKE_LIVE=1`),
`chat_ui_spike_test.rb` (E, 3 system tests, screenshots in `test/spike/screens/`). Each spike's
results file (`SPIKE_A_RESULTS.md` … `SPIKE_E_RESULTS.md`) has the full table.
**Status:** the results are folded into [`pr-6-chat.md`](pr-6-chat.md) and section 8.4 of
[`ai-plumbing-redesign.md`](ai-plumbing-redesign.md).

## What changed the plan

| Spike | Finding | Change |
|---|---|---|
| A | `order(:id).last` on random uuids isn't a bug: it's called on the `has_many`, whose `created_at, id` order comes first | No uuid v7 ids, no internals patch, no upstream PR |
| A | An empty `ruby_llm_models` gets RubyLLM's whole catalog (about 2,000 rows) copied in on the first chat | `Ai::ModelRegistry.sync!` in M3 and at boot, then `RubyLLM.models.load_from_store` |
| A | A chat saved before it has a model gets `RubyLLM.config.default_model` | `Chat.start!` builds the chat with the routed model before saving |
| A | The OpenAI provider uses the Responses API even on llama.cpp or Ollama bases | One provider slug per Sure endpoint, with `config.<slug>_protocol` |
| A | `Usage.ledger = nil` keeps one-off calls out of `ruby_llm_usages`; the persisted chat still writes its rows, which `NativeContent` reads | The table is created; generations don't write it |
| B | A tool that raises leaves its round open, and the next `complete` runs it again (#1664) | `SureTool` never raises |
| B | `RunClaims.process_exits_by` is public; its wiring is Solid Queue's only | Sidekiq `:shutdown` hook |
| B | `Chat.interrupted` finds lapsed claims, not an unanswered message nobody claimed | The reaper's second query |
| C | A Hash tool result is HTML-escaped on the way out (#1832) | `SureTool` returns `JSON.generate(result)` |
| C | `with_context_budget` trims tool results only | Turn dropping stays, in `Ai::Conversation`, on `to_llm.messages` |
| D | WebMock buffers whole responses even with `allow_net_connect!` | Live and e2e tests disable WebMock and VCR |
| D | A reasoning model that spends its output budget ends with `content: nil` and no `reply_error` | Empty-answer guard |
| D | Kilo's gateway refuses `store` and `previous_response_id` | Confirms dropping chaining |
| D | OpenClaw's first turn on a new session took 290–523 s on llama.cpp; its replies have no `usage` | 6d's deadline allows a slow first run; the turn is counted with no tokens |
| E | On turbo-rails before 2.0.21, the gem's refresh broadcasts go to `<chat>:request_id`, which no page subscribes to | 6a turns the gem's broadcasts off and sends each message's partial, so no bump; crmne/ruby_llm#1923 |
| E | A refresh during a stream wipes the streamed text without the gem's `chat-message` Stimulus controller | 6a sends no refresh, so the controller isn't used |
| E | After Stop, a message queued during the reply is still answered | 6b's Stop withdraws queued messages |

## What passed as planned

- The storage spike's 8 cases on 2.2.3 and Sure's tables; one driver per chat (`step` while
  `complete` runs does nothing); the round cap then `choice: :none`; cancel mid-stream and while a
  tool runs; the gate's interrupt with no tool run twice; tool threads inheriting the capsule and
  lane through fiber storage.
- Migrations: 10,000 messages, 5,625 tool calls and 2,500 chats in 7.3 s for all five; every call
  has its result; Gemini signatures kept; a #3442 seeded chat and migrated history continue.
- `tool_call_id` unique per message: the gem scopes its lookups to the chat and renumbers ids a
  server reuses.
- A provider slug per endpoint strips one endpoint's reasoning and signatures before another sees
  them, with no Sure filter.
- The byte prefix across a reload (#5078), tool round included.
- Live: a streamed tool round, a reload and a second turn on llama.cpp, Kilo free, Haiku 4.5
  through Kilo's `/v1/messages` and `gpt-5-mini` through Kilo's `/responses`; two calls in one
  response; Stop landing 0.4 s after the request; the heartbeat renewing every 15 s; OpenClaw's
  agent headers with a session per chat.
- The chat page: streaming, the waiting indicator and Stop from `chat.running?`, the queued bubble,
  the approval card over `pending_questions`, `reply_error` in `DS::Alert`, and the reasoning
  disclosure from `thinking_text`.

## Not covered

- The cost of stateless Responses against `previous_response_id`: needs a funded OpenAI key.
- The real `Ai::Sequencer` interrupt and the heartbeat during a long gate wait: tested with 6a's
  driver.
- `with_compaction` (provider-side only) and a 4k Ollama model live.
- The gate status text in the waiting indicator, mobile and dark-mode layouts.

## RubyLLM version

6a builds on 2.2.3. 6b and 6c need the next release: #1759 (cancel a chat waiting on a person),
#1824 (approval marked accepted) and #1789 (resume an unfinished reply below new instructions)
were merged on 2026-11-26 and aren't released yet.

## How to re-run

```
cd sure-ai-chat-spike             # branch spike/chat-pr6
PARALLEL_WORKERS=1 bin/rails test test/spike/chat_tables_spike_test.rb \
  test/spike/chat_driver_spike_test.rb test/spike/chat_history_spike_test.rb
E2E_BROWSER=headless_chrome bin/rails test test/spike/chat_ui_spike_test.rb
SPIKE_LIVE=1 bin/rails test test/spike/chat_live_spike_test.rb   # needs .env.local keys
```
