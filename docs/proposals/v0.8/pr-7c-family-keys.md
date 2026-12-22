# PR 7c: A family's own keys, models, routes and spending limits (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §4.2 ("A family's own
keys, models and routes"), §5.3, §5.4, §5.5, §6 and §19 item 7c, and
[`pr-7b-instance-ai-pages.md`](pr-7b-instance-ai-pages.md). Register rows: "A family's own key"
and "Per-family cost caps" in [`rubyllm-spike-report.md`](rubyllm-spike-report.md).
**Status** (2026-12-13): built, draft PR #6443 on stack #6292. Reworked the same day for per-family routes and
operator spending limits. Branch `feat/ai-family-keys`, worktree `~/src/sure-ai-7c`, test database
`sure_test_ai_7c`. It is stacked on 7b (`feat/ai-instance-pages`), at the top of stack #6292.
Issues #3037, #4776 and #5837 ask for it. Code references are to RubyLLM 2.2.3.

**Reworked** (2026-12-22, call by @josh-sanders): the pages follow
[`ai-settings-pages.md`](ai-settings-pages.md), section "7c". It replaces this plan's
keys, family routes and families index pages, and the "Off" button. Where the two differ, that document applies.

## Outcome

A household chooses which models each AI feature uses, from the operator's models and from models
on its own provider keys. It sees what it spends against the limits that apply to it. The
operator limits what each family may spend on the operator's keys. This replaces #4776's family
provider settings.

## Done when (§19 7c)

- [ ] **Routes.** A family admin can customise any feature's route except `embed` and the shadow
      routes. A route the family hasn't customised uses the instance route.
- [ ] **Off.** "Off" is a route choice. It shows as "Not configured", with the warning that the AI
      features page (7d) is where features are turned off.
- [ ] **Own models.** A family model always runs on the family's own key, and never on the
      operator's. It may have no price.
- [ ] **Own keys.** A family's key is used for that family's calls only, and is never shown back.
      One family's 429 or 401 doesn't mark another family's key down.
- [ ] **Key-less endpoints.** A key-less paid endpoint is marked down once and then skipped, for
      every family without a key of its own.
- [ ] **Limits.** Three optional monthly limits are enforced before each call:
      - the endpoint limit (7b), on everyone's spend on the operator's key;
      - the operator's limit for a family, on that family's spend on the operator's keys;
      - the family's own limit, on its spend on its own keys.

      At a limit, only paid models stop. A model counts as free only when its price is
      explicitly $0. A model with no price stops.
- [ ] **Who sees what.** The super admin sees each family's spend on the operator's keys. The
      super admin never sees a family's keys, models or spend on its own keys. The family sees
      both of its totals and every limit that applies to it.
- [ ] **The limit-reached message.** It names the limit and the day it resets, wherever a feature
      becomes unavailable (`:cost_cap_reached`).
- [ ] **Key check.** Saving a key queues a probe on an AI worker. The result arrives by Turbo
      Stream, and the web never calls a model.
- [ ] **Usage.** `llm_usages.family_key` records who paid for each call.
- [ ] **`embed`.** It is untouched (user call below).
- [ ] **Endpoint deletion.** An endpoint or model deleted by a reload or on 7b's pages deletes the
      family keys, models and route entries on it, and says how many.
- [x] **A route emptied by a super admin** (added 2026-12-17) is set to Off and shows "Not configured".
      It never falls back to the instance route, which may be cloud. A family that empties its
      own route, by removing its key or model, still returns to the instance route.

## Design

```mermaid
flowchart TD
  R["Ai::Router#resolve(feature)"] --> E{"embed or a shadow route?"}
  E -->|"yes (until 7e)"| I["instance route"]
  E -->|"no"| FR{"family customised this route?"}
  FR -->|"no"| I
  FR -->|"Off"| NC[":not_configured"]
  FR -->|"yes"| F["family route: operator models and own models, in the family's order"]
  I --> K["key per entry: own model → family key; operator model → family key if it has one on that endpoint, else the endpoint's key"]
  F --> K
  K --> CAP["priced line: drop paid entries over any limit that covers their key"]
  CAP -->|"none left and some capped"| CC[":cost_cap_reached (which limit, reset day)"]
  CAP --> PLAN["Ai::Plan → Sequencer, DownMarks per credential"]
```

```mermaid
flowchart LR
  subgraph op["operator's keys (family_key false)"]
    EC["endpoint limit, ai_endpoints.monthly_cost_cap (7b): all families on that endpoint"]
    FC["family limit, families.ai_operator_cost_cap: one family, every endpoint"]
  end
  subgraph own["family's keys (family_key true)"]
    OC["own limit, families.ai_own_cost_cap: one family, every own key"]
  end
  SA["super admin sees"] --> EC
  SA --> FC
  FA["family admin sees"] --> FC
  FA --> OC
  FA -->|"only when reached, in the message"| EC
```

```mermaid
sequenceDiagram
  participant FA as family admin
  participant K as Settings::Ai::KeysController
  participant DB as ai_endpoint_credentials
  participant J as Ai::KeyProbeJob (ai_interactive)
  participant P as AiHealth::Probe
  FA->>K: PATCH /settings/ai/keys (key)
  K->>DB: save (encrypted); "checking…"
  K->>J: perform_later(credential_id) — no key in Redis
  J->>P: llm check on the endpoint with the family key
  J->>DB: check_result, checked_at
  J-->>FA: Turbo Stream replace of the endpoint's row
```

### Schema (one migration, current Rails version; schema.rb hand-edited, never run here)

| Table or column | Columns |
|---|---|
| `ai_endpoint_credentials` | `family_id` (fk), `ai_endpoint_id` (fk, `on_delete: :cascade`), `api_key` (text, encrypted), `check_result` (string, null), `checked_at`; unique `[family_id, ai_endpoint_id]` |
| `ai_family_models` | `ai_endpoint_credential_id` (fk, cascade), `name`, `capabilities` (string[]), `input_cost_per_mtok`, `output_cost_per_mtok` (decimal 12,6, null: no price); unique `[ai_endpoint_credential_id, name]` |
| `ai_family_routes` | `family_id` (fk), `feature`, `off` (boolean, default false); unique `[family_id, feature]` |
| `ai_family_route_entries` | `ai_family_route_id` (fk, cascade), `position`, `ai_model_id` (fk, cascade, null), `ai_family_model_id` (fk, cascade, null); check: exactly one of the two model ids; unique `[ai_family_route_id, position]` |
| `families.ai_operator_cost_cap` | decimal 10,2, null: no limit. Set by a super admin |
| `families.ai_own_cost_cap` | decimal 10,2, null: no limit. Set by a family admin |
| `llm_usages.family_key` | boolean, default `false`, null false; indexes `[family_id, family_key, created_at]` and `[provider, created_at] where not family_key` |

A family model hangs off the family's credential, so removing a key removes the models that need
it. Deletion cascades down from the endpoint: the endpoint, then its credentials, then their
family models, then their route entries. Removing an operator model removes its family route
entries too. A family route left with no entries, and not Off, is deleted in the same transaction,
so the feature goes back to the instance route. It is never saved empty.

`families.ai_instance_models` from the earlier plan is not added. A family that wants only its own
models customises each route with only those.

### Routing

`Family::AiSettings#ai_routes_for(feature, config:)` builds the route. `Ai::Router` calls it in
place of `config.routes_for`, and uses the instance route when there is no family (evals, system
calls).

- **Which route.**
  - `embed` and the `shadow_*` routes always use the instance route (until 7e).
  - Otherwise the family's route for that feature is used if it has one, else the instance route.
  - Off resolves `:not_configured`.
- **Agent endpoints** are never offered in a family route. External chat uses the agent entries
  in the instance `chat` route, as today.
- **Which key, per entry.**
  - A family model runs on the family's key, always.
  - An operator model runs on the family's key when the family has one on that endpoint. This is
    §4.2's "an Anthropic key only → haiku on the family's key".
  - Otherwise it runs on the endpoint's key, or with no key.
  - An entry is never retried on another key.
- **Family models' capabilities.** They come from RubyLLM's registry entry when there is one,
  through one mapping constant:
  - `function_calling` → `tools`
  - `vision` and `streaming` keep their names
  - `structured_output` keeps its name
  - `reasoning` → `thinking`
  - a `pdf` input → `documents`
  - an `embeddings` output → `embedding`

  For a model the registry doesn't list, the family admin ticks the capabilities, as a super admin
  does for a local model. The router's existing `capable` line drops models that lack what a
  feature needs. Ticks are facts about the model, never a permission.
- **`Ai::Route` gains `family_key`** (boolean) and `price` (input and output per million, or
  nil). `family_key` goes into `to_event`, so `UsageSubscriber` writes `llm_usages.family_key`.
  `Ai::Config::Endpoint` gains nothing here, so the config structure and its digest are unchanged
  by 7c.
- **Down marks need no change.** `Ai::DownMarks.credential` already digests the URL, key and
  headers:
  - A family key gets its own key and model marks.
  - Every key-less family shares the empty key's mark. A paid endpoint's 401 or 402 marks it once,
    and every family without a key skips it.
  - The tests pin this.
- **No global stamp bump.** Family keys, models, routes and limits are family data, read on each
  resolve. They are not part of the `Ai::Config` snapshot, so a family's save doesn't make every
  process rebuild it. This replaces §4.6's line that `AiEndpointCredential` bumps the stamp.

### Spending limits

7b adds `Ai::Spend` and the endpoint limit. 7c adds the two family limits to the same router line.

- **Paid or free.**
  - A model is free only when its input and output prices are both $0. The price comes from the
    model row (an operator model or a family model), else from RubyLLM's registry.
  - A model with no price is paid. Its calls add $0 to every total, so the totals can't see it.
    It still stops when a limit that covers its key is reached.
  - The model forms warn about this: "No price: this model's spend isn't counted, and it stops
    when a limit is reached."
- **Which limits cover an entry:**
  - an entry on the operator's key: the endpoint limit and the operator's limit for the family;
  - an entry on the family's key: the family's own limit only.
- **The month** is the calendar month in UTC. The message gives the reset day.
- **Totals.** Each one is a sum of `llm_usages.estimated_cost` for the month:

  | Total | Rows |
  |---|---|
  | Endpoint | `provider = endpoint name`, `family_key = false`, every family |
  | Family on operator keys | `family_id`, `family_key = false` |
  | Family on own keys | `family_id`, `family_key = true` |

  `Ai::Spend.for(family:, endpoints:)` gets all three in two grouped queries, with the indexes
  above.
- **The router line** (`priced`, which replaces the earlier plan's `keyed`) drops a paid entry when
  any limit that covers it is reached. Free entries stay. If nothing is left and something was
  dropped, the result is `:cost_cap_reached`.
- **`Ai::Availability` gains `detail`.** It holds the limit (`:endpoint`, `:operator_family` or
  `:own`), the endpoint name for an endpoint limit, the amount, and the reset day.
- **It is checked before the call.** The call that crosses a limit finishes, so a total can go
  over by one call or batch. Calls running at the same moment can add a few more.

### Pages

| Page | Who | Shows |
|---|---|---|
| Our routes (`/settings/ai/family_routes`) | family admins | One row per feature except `embed` and the shadow routes, marked "Instance default" or "Customised". "Customise" copies the instance route as the starting list. The family can add, remove and reorder operator models and its own models, each with one chip, "Our key" or "Server's key", and its price or "free". Every feature but Chat has "Copy our chat route", which replaces the list with the models in the family's chat route (customised or default) that can do the feature, without agents or overrides. "Reset to default" deletes the list. "Turn off" is a quiet trailing link that sets Off. Same names and order as 7b's routes page: Chat, Categories, Merchants, Bills, PDF import. |
| Keys and spending (`/settings/ai/keys`) | family admins | A **Spending** card first, then **Keys** and **Our models** |
| Families (`/settings/ai/families`) | super admins | One row per family: its spend on the operator's keys this month, and the operator's limit for it (editable) |

- **The Spending card:**
  - "On the server's keys: $3.10 of $5.00 (limit set by your server admin)".
  - "On our keys: $8.40 of $20.00", with the field for the family's own limit.
  - A banner when any limit that affects the family is reached. That includes an endpoint limit,
    which the family otherwise doesn't see.
- **Keys:**
  - One row per cloud endpoint that isn't an agent. A row is listed even when the family can't add
    a key, so the admin sees what the instance offers.
  - The own-key field (masked) shows when the admin doesn't manage the instance, or when the
    endpoint has no key of its own (§6).
  - The check status: "Checking…", "Working", or the failure in words.
  - An endpoint whose key-less credential is marked down says "Add your own key to use this
    endpoint".
  - Removing a key names the family models and route entries that go with it.
- **Our models:**
  - Listed under each endpoint the family holds a key for.
  - The name picker suggests the registry's models for the endpoint's RubyLLM provider, and accepts
    any name.
  - Capabilities and prices are filled from the registry. They can be edited, or left blank for a
    model the registry doesn't list. A blank price shows the no-price warning.
- **Off.** A route set to Off shows "Not configured", with: "Your household won't use AI for
  <feature>. To turn a feature off, use AI features." The link is shown only once 7d's page
  exists. Until then the sentence ends at "off".
- **The Families page** shows nothing about a family's keys, models, routes or spend on its own
  keys. It sits beside 7b's endpoints page in the AI settings nav.
- **The message**, through `Ai::Availability#detail` and 7b's notice: "AI spending limit reached:
  <the server's limit for Kilo | your server admin's limit for this household | your household's
  own limit> ($5.00). Paid models resume on 1 January; free models keep running." Members see it
  where the feature would be. The family admin sees it on the Spending card too.

**Design decisions** (2026-12-12, from the sketch review):

- Our routes is its own page, mirroring the super admin's split between Endpoints and Routes.
  Keys and spending is about money and credentials.
- Customise is the primary action and Copy our chat route the secondary one. Turn off is a quiet
  trailing link, because it is rarely right and consent (7d) is where features are turned off.
- Families sits under AI · instance next to Endpoints, because it is AI spending, not account
  management.
- Each entry carries one key chip. The page footer explains which key a server model uses,
  instead of repeating it on every row.

### Code

| Piece | File |
|---|---|
| Models | `app/models/ai_endpoint_credential.rb`, `ai_family_model.rb`, `ai_family_route.rb`, `ai_family_route_entry.rb` |
| Family's route, key per entry | `app/models/family/ai_settings.rb` (`ai_routes_for`) |
| Family totals and limits | `Ai::Spend` (7b's PORO), with family totals added |
| Router `priced` line, `:cost_cap_reached` detail | `app/models/ai/router.rb`, `Ai::Availability`, `Ai::Route` (`family_key`, `price`, `paid?`) |
| Registry lookup and capability mapping | `app/models/ai/model_registry.rb` (`models_for(endpoint)`, `capabilities_for`) |
| Probe job and broadcast | `app/jobs/ai/key_probe_job.rb`, `AiHealth::Probe#llm` with the credential |
| Usage | `Ai::Route#to_event`, `Ai::Instrumentation::UsageSubscriber` |
| Pages | `app/controllers/settings/ai/{keys,family_models,family_routes,families}_controller.rb`, `app/views/settings/ai/{keys,family_routes,families}/**`, nav entries |
| Deletion counts | `Ai::ConfigLoader.write_tables` and `Ai::ConfigEdit` (log and `DebugLogEntry`), 7b's endpoint and model delete dialogs |

## User calls (@josh-sanders, 2026-12-12)

- **Routes per family.**
  - The instance route is the default. A family may customise any feature's route, which replaces
    the earlier "our models first" and `ai_instance_models`.
  - A route the family hasn't customised uses the default, and a route is never saved empty.
  - "Off" is an explicit choice, shown as "Not configured" with a warning pointing at consent
    (7d).
- **A family with its own key chooses its models**, including models with no price, because the
  family pays.
- **Families may freely use the operator's models.** There is no per-model switch, and no lock
  in 7c.
  - Capability ticks are facts, not permissions.
  - Operators control spend with limits. An operator who wants Opus held tighter than Haiku can
    put it on a second endpoint with the same URL and key, and limit that endpoint.
- **Limits:**
  - optional per endpoint, on everyone's spend on the operator's key (7b);
  - optional per family, on that family's spend on the operator's keys, one total across
    endpoints;
  - the family's own limit on its own keys, also one total.

  This reverses the register's "nothing caps a family on the operator's key".
- **At a limit only paid models stop.** A model is free only when priced at $0 explicitly. A model
  with no price stops.
- **Visibility.**
  - The super admin sees each family's spend on the operator's keys, and never the family's keys
    or its spend on them.
  - The family sees its totals and limits, and gets the limit-reached message.
- **`embed` and shadow routes stay on the instance route until 7e.**
  - §5.5's rule needs a family admin to confirm moving or deleting indexed copies, and that screen
    is 7e's.
  - A family embedding model with other dimensions would also break pgvector before 7e's
    dimension check.
- **Endpoint removal deletes, and says so.**
  - An endpoint deleted by a reload (renamed or dropped in `AI_CONFIG`) or on 7b's page deletes
    every family key, model and route entry on it, as §4.4 says.
  - The loader logs, and writes a `DebugLogEntry` naming the endpoint and how many families lost
    something.
  - 7b's delete dialog names that count before the super admin confirms.
  - Retiring endpoints was rejected: it needs a retired state in the tables, the loader and every
    page.
- **Carried over from the redesign:**
  - Key-less calls are sent.
  - Only a super admin adds local models, because families add models only on cloud endpoints
    they hold a key for.
  - Family keys are never in the config or the export.

## Technical calls

- **The key for an operator model is derived, not chosen per entry.** A family with a key on an
  endpoint pays for that endpoint's models in its routes. One rule is simpler than a per-entry
  choice, and matches §4.2.
- **Family routes store references, not names.** Entries point at `ai_models` or
  `ai_family_models` rows, so deletions cascade, and a renamed operator model stays in the
  family's route.
- **Saves replace the whole list.** `FamilyRoutesController#update` replaces the feature's
  entries in one transaction, as 7b's routes page does, with up and down buttons and no
  drag-and-drop JavaScript.
- **The probe job takes the credential id, never the key**, so no secret reaches Redis.
  - It runs on `ai_interactive` (an AI worker), and checks the family's first model on the
    endpoint, else the endpoint's first model.
  - Its result is stored on the credential and broadcast to `[family, :ai_keys]`.
  - Declared capabilities are checked by 8a's health probes, as for local models.
- **Credentials live on the instance endpoint row** (`ai_endpoint_id`). Endpoints are upserted by
  name (7a), so a reload that keeps the name keeps every family key, model and route.
- **The registry lookup uses the endpoint's RubyLLM provider slug.** That is `openai`,
  `anthropic`, `openrouter`, `gemini` or `mistral`, and so on. A compatible endpoint with a
  custom URL gets no suggestions, but any name can be typed.
- **Spend is not predicted.**
  - RubyLLM 2.2.3 can count a request's input tokens (`Chat#count_tokens`), but only where the
    provider has a counting endpoint, and at the cost of a round trip. It can't know the output.
  - So the router compares the month's recorded spend with the limit.
- **One family can't use another's key, models or routes.** They are reached only through
  `Current.family`, and the router reads only `@family`'s.
- **Calls made during the build** (2026-12-13):
  - **Who paid is derived from the key, not carried on `Ai::Route`.** `Ai::Config#family_key?`
    says a call's endpoint carries a key that is set and isn't the instance endpoint's.
    `Ai::CallContext` records it, `UsageSubscriber` writes `llm_usages.family_key`, and `Ai::Spend`
    picks the limits with it. No member is added to `Ai::Route` or `Ai::Config::Endpoint`, so
    transports, the config structure and its digest are untouched. A household that enters the
    server's own key is counted as server spend.
  - **Streaming from the registry.** RubyLLM 2.2.3's registry has no streaming capability, so a
    suggested model with text output gets `streaming`; without it no suggestion could serve chat.
  - **Registry facts are filled on save, not in the browser.** A family model whose name the
    registry lists takes its capabilities and prices when the admin leaves them blank. No
    JavaScript.
  - **Deletion counts live in `Ai::FamilyData`**, used by the loader and the endpoint and model
    delete actions inside `Ai::ConfigEdit`, and by 7b's delete dialogs.
  - **The key check's broadcast replaces only the key's status**, since a broadcast has no
    `Current.user` to render the whole row with.
  - **The Families page isn't paginated.** A large hosted instance will want paging or a search;
    follow-up if needed.
  - **7b's move helper fixed.** A move past either end of a list built a wrong list (hidden behind
    disabled buttons); both routes pages now share `Settings::Ai::RoutesHelper.moved`.

## Tests

- **`Family::AiSettings#ai_routes_for`:**
  - Not customised → the instance route.
  - Customised → the family's order.
  - Off → nothing.
  - `embed` and `shadow_categorize` → the instance route.
  - Key per entry: an own model gets the family key, an operator model gets the family key where
    the family has one, and the endpoint key otherwise.
  - §4.2's table, reworked as routes.
- **Router and limits:**
  - Each of the three limits drops paid entries on the keys it covers, and only those.
  - A $0 model keeps running past every limit, and a model with no price stops.
  - When nothing is left: `:cost_cap_reached`, with the right `detail`.
  - With no family, the instance route is used.
- **`Ai::Spend`:**
  - It splits operator-key and own-key spend.
  - The endpoint total spans families.
  - The month is UTC.
- **Sequencer and failover:**
  - A family-key failure never retries on the endpoint's key.
  - A family route with only own models never reaches an operator key or a local endpoint.
- **Down marks:**
  - A 429 on family A's key leaves family B's key and the instance key up.
  - A key-less 401 marks once, then is skipped by a job for every key-less family. A family with a
    key is unaffected.
- **Usage:** `family_key` is recorded true on a family key and false otherwise.
- **Controllers:**
  - Family pages are for family admins only; the Families page is for super admins only.
  - The key is masked, and a masked submit keeps it.
  - Fields show according to §6's own-key rule.
  - A family model needs the family's key on its endpoint.
  - Another family's records are not found.
  - The Families page never renders own-key spend or keys.
- **Deletion:**
  - Dropping an endpoint or an operator model deletes the credentials, family models and entries
    on it, deletes routes left empty, and logs the count.
  - Removing a key deletes its family models.
- **Job:** it probes with the family key, stores the result and broadcasts the stream. No key is
  in the job arguments.
- **System test:**
  - A family admin adds a key, sees "Checking…" then "Working", adds a model, and customises
    `categorize` to that model and then an operator model.
  - The family admin sets an own limit. A seeded spend over it shows the banner, and the
    categorize call falls through to the free operator model.

## Size (guide: ~1,000–3,000 new production lines)

| Part | Estimate |
|---|---|
| Migration, four models, `Family::AiSettings` additions | ~350 |
| Router `priced` line, family totals in `Ai::Spend`, `Ai::Route` and `Availability` detail, usage | ~200 |
| Registry lookup and capability mapping | ~80 |
| Probe job and broadcast | ~100 |
| Keys and spending, family models, family routes and families pages; nav; locale | ~1,300 |
| **New production lines** | **~2,050** |

## Compliance with the spike register and RubyLLM

| Register entry or RubyLLM note | 7c |
|---|---|
| A family's own key fails over only to its own keys (was `ai_instance_models` off) | Now the family's route decides. An entry never moves to another key, and a route of own models only never reaches an operator key; sequencer test |
| Per-family cost caps (was: own key only, PR 9 → 7c) | **Changed by the 2026-12-12 call:** the operator's per-family limit on its keys, the family's own limit on its keys, and 7b's endpoint limit. All are checked before the call |
| Down marks: the smallest thing proved broken (server, key, model) | Unchanged; the credential digest makes each family key its own mark |
| Usage from `usage.ruby_llm` events, one row per request | Plus `family_key` |
| No RubyLLM `with_fallbacks` inside an entry | None added |
| RubyLLM registry: a retired model may still be listed | The probe on save catches a model the provider no longer serves; `ModelMissing` marks it down |
| RubyLLM `Models#by_provider`, `Model::Info#pricing` (2.2.3) | Used for suggestions, capabilities and prices. Commit 5c4672b4a on `main` (bare aliases across providers) may add matches on upgrade |
| RubyLLM `Chat#count_tokens` (2.2.3) | Not used: input only, not on every provider, and an extra request |
| RubyLLM context per transport | `Ai::Transport.for(endpoint)` builds a transport per call, so a family key gets its own `RubyLLM.context`; nothing is cached across keys |

## Known limits and follow-ups

- **`embed` and shadow routes:** family keys, models and routes wait for 7e.
- **Limits:**
  - They are in US dollars, as `estimated_cost` records, and can overshoot by a call or a batch.
  - Spend on unpriced models isn't counted.
  - An endpoint's total restarts when the endpoint is renamed, because `llm_usages.provider`
    holds the name.
- **Customising every feature one by one:** a family that wants only its own models customises
  each route. A "use for every feature" action can follow if families ask.
- **No endpoint checkboxes** (call by @josh-sanders, 2026-12-17): a family's routes decide where its
  data goes, so blocking endpoints was dropped. Switching off a member is 7d's.
- **#4776:** 7c replaces its family provider settings: credentials, family routing, no fallback
  to the instance's keys, and a key check (queued here, not in the request).
  - Its onboarding step landed as #5808, and its document stores are 7e's. Its agent
    instructions and telemetry stay in #5837.
  - One difference: a family adds keys only for endpoints the operator created, possibly
    without a key. It can't add its own base URL (§20).
  - Guidance for maintainers is posted on #4776 (2026-12-12). When 7c merges, they decide whether to close it, as that comment sets out.
- **Custom gateway URLs get no suggestions** (Kilo, say). Follow-up #6418 (from #3694) would
  list the endpoint's `/models` with the family's own key, which on OpenRouter
  (`/models/user`) shows only what that key can use.
- **#4574 (onboarding playbooks): supported, not built.**
  - A "Basic AI" playbook can show 7c's key-check status (Checking, Working, or the failure) and
    `Ai.availability(feature)`'s reason. It can then resume from confirmed state, either by
    subscribing to `[family, :ai_keys]` or by checking again.
  - "No AI" relies on 7d's consent.
- **#4779 (onboarding "No AI" everywhere):** not 7c, whose Off route isn't consent. 7d closes it
  (redesign §19 7d).
