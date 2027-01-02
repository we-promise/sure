# Setting up AI

This guide explains what Sure uses AI for, how a self-hosted instance sets it up, and how to run,
watch and troubleshoot it.

> 👉 Help us by taking a structured approach to your issue reporting. 🙏

Upgrading from a release that set AI up with environment variables (`OPENAI_ACCESS_TOKEN`,
`LLM_*`, `EXTERNAL_ASSISTANT_*` and the rest)? Read the [upgrade notes](../releases/upgrades/next.md)
first: those variables are deprecated, and the [last section](#deprecated-environment-variables) of
this guide lists what replaced each one.

## What AI does in Sure

Each AI feature has a route: the models it uses, in the order they're tried.

| Feature | Route | What it does |
| --- | --- | --- |
| Chat | `chat` | The assistant answers questions about the household's finances, calling Sure's tools for accounts, transactions, budgets and documents |
| Categories | `categorize` | Background jobs pick each transaction's category from the household's list |
| Merchants | `detect_merchants`, `enhance_merchants` | Background jobs find the merchant behind each transaction, and fill in provider merchants' details |
| Bills | `bill_setup` | Suggests how to set up a recurring bill |
| PDF import | `extract_pdf` | Reads an uploaded statement's transactions and balances |
| Documents | `embed` | Indexes the household's documents, so chat can search them |
| Comparison | `shadow_categorize` | Runs a share of categorization on a second model, to compare; its answers are never applied |

The routing table in the [AI pipeline guide](../llm-guides/ai-pipeline.md#routing-and-consent) shows
what each one needs from a model and sends. Insights never use AI: their text comes from templates.

An instance sets AI up in one of three ways, and one owns the configuration at a time:

| Setup | How | Changed by |
| --- | --- | --- |
| **No AI** (a new install) | Nothing set | — |
| **The settings pages** (default) | **Settings → Server AI** and **Settings → Documents** | Saving a page; every process reads the change on its next AI call |
| **The AI config file** | A YAML file, with `AI_CONFIG` pointing at it on the AI workers | Editing the file and restarting those workers; the pages show it read-only |

On a self-hosted install, whoever manages instance settings (the super admin, or the one
household's admin on a single-household install) sets up the providers and models. Each household
then decides which features send its data, on **Settings → AI features**, and each member has their
own AI switch.

The pages and the file use different words for the same things: a **provider** on the pages is an entry
under `endpoints` in the file, and **Models for each feature** are its `routes`.

**Where to look:** the AI settings pages are for setting AI up, and each shows whether its own settings
work and what they cost. **System health → AI** is for what runs it: workers, queues, tracing and the text
for a bug report. Nothing there can be changed.

## Quickstart

With a key from a cloud provider such as OpenAI or Anthropic:

1. Open **Settings → Server AI** and choose **Add provider**.
2. Find the provider by its name, or by a model it brings, and choose **Set up**.
3. Paste the key and save. The key is never shown again. A provider that brings its own models, such as
   OpenAI or Anthropic, sets up chat by itself, and the other features use chat's models.
4. If it brings none, choose **Add a model** on its page, then **Use for chat**. Where Sure can't tell what
   the model can do, tick **Tools** for a model that supports them: chat needs it.
5. On **Settings → AI features**, a household admin turns on the features the household wants, and AI for
   themselves. Other members turn on their own AI switch when Sure asks.

No restart is needed. Saving a provider sends it a small made-up request, and its row then says whether it
works. **Run checks** on **Settings → Server AI** checks them all.

To keep the configuration in a file instead, see [The AI config file](#the-ai-config-file).

## Local models

A model server on your own network (Ollama, llama.cpp, LM Studio or another OpenAI-compatible
server) is a provider like any other. Nothing leaves your network, and calls cost nothing per
request, but you need the hardware: a 7–8B model wants about 8 GB of GPU memory, 13–14B models
16 GB, and 30B+ models 24 GB or more. A CPU works, 10–100 times slower.

### Adding a model server

On **Settings → Server AI**, choose **Add provider**, then the server's preset (**Ollama**,
**llama.cpp** or **LM Studio**), and set:

- **Address.** The URL Sure's containers reach it on, ending in `/v1`:
  - **In the same Compose project**, the service name: `http://ollama:11434/v1`, as
    [`compose.example.ai.yml`](../../compose.example.ai.yml) runs it with `--profile local-ai`.
  - **On the Docker host** (running beside Docker rather than in it):
    `http://host.docker.internal:11434/v1` (Ollama's port). On Linux, give the `web` and `worker`
    services `extra_hosts: ["host.docker.internal:host-gateway"]`.
  - Behind the bundled Pipelock proxy, add the host to `NO_PROXY` so local calls go direct.
- **On your own network.** On for an `http://` address unless set otherwise. Sure then sends the server
  fewer requests at once, and tells households that their data stays on the server's own network.
- **Timeout**, on the provider's page. One request's limit. Slow local models need more than the default
  60 seconds: start at 300.
- **Models.** Add the models you pulled, each with what it can do (**Tools** for chat, **Structured
  output** for the background features, **Vision** for scanned PDFs, **Embedding** for documents),
  its **context window** and, for background work, its **items per call**.

**Add a model** lists what the server has. For Ollama, LM Studio and llama.cpp the form starts from what
the server says the model can do, without running it. llama.cpp doesn't say whether a model is for
embedding, so tick that yourself. The context window is filled in only when the server gives the one it's
running with, not the longest the model was trained for. Then choose **Use for chat** on the provider's page, and an
embedding model (such as `mxbai-embed-large`, 1024 dimensions) on **Settings → Documents**.

With `compose.example.ai.yml`, pull the models first:

```bash
docker compose -f compose.example.ai.yml --profile local-ai up -d --wait ollama
docker compose -f compose.example.ai.yml exec ollama ollama pull llama3.1:8b
docker compose -f compose.example.ai.yml exec ollama ollama pull mxbai-embed-large
```

The same setup is written out, commented, in the AI compose's
[`ai.example.yml`](#the-ai-config-file). To use the file instead of the pages, uncomment
`endpoints:` with its two Ollama endpoints (`openai_compatible` and `embed`), then `routes:` with
the routes you want, keeping only those endpoints' models in each (the file routes nothing
by itself, and a route naming a commented endpoint stops it loading), then `AI_CONFIG`.

### Context window

A model's **context window** is the tokens one request may use. Sure sizes background batches to
fit it, and leaves a long chat's oldest turns out once it outgrows it; below 4,096 tokens, the
chat's system prompt lists accounts and categories only as counts, and the model fetches them with
tools. A route entry can set a smaller window for that feature only. Left blank, chat takes the
window RubyLLM's model list gives a model it knows, on any endpoint; otherwise Sure doesn't slice by
tokens.

It must not exceed the server's own. With the `llama_cpp` and `ollama` presets, a check
reads the window the server runs the model with, and warns when the model is set to a larger one.

> [!IMPORTANT]
> **Ollama caps each model's context at 4,096 tokens by default and truncates longer requests
> silently.** Sure sends the assistant's tool definitions with every request, so a small context can
> cut off tool results mid-turn, and the assistant then answers that it has no financial data even
> though `get_accounts` ran fine. Sure talks to Ollama's OpenAI-compatible endpoint, which can't set
> `num_ctx` per request: set the server-wide default by starting `ollama serve` with
> `OLLAMA_CONTEXT_LENGTH=16384` (as `compose.example.ai.yml` does), or bake it into a model with a
> Modelfile (`PARAMETER num_ctx 16384`, then `ollama create`). Keep it above the model's context
> window in Sure plus tool definitions and the reply, and raise the two together if long chats or
> large batches come back truncated.

### Timeouts and tool rounds

Three limits apply to a chat turn, over different spans:

- **The provider's timeout**: each request to the model, on its own.
- **Rounds of lookups** (**Settings → Server AI**, under **Chat replies**, default 8): how many
  rounds of tool calls one reply may take. A turn costs up to `1 + rounds` model requests; after the
  last round the model answers once more without tools.
- **Time limit** (same place, default 90 seconds, at least 30): the whole turn. Its clock
  starts when the reply's job starts.

Size the turn timeout as a sum, not just a number larger than the endpoint's:

```text
chat turn timeout ≥ (1 + tool rounds) × endpoint timeout + tool execution
```

Lowering the tool rounds is usually the cheaper lever, because it divides the first term: with 2
rounds and a 300-second endpoint timeout a turn needs `(1 + 2) × 300 = 900` seconds of model time;
add headroom and set 1200. Long tool chains then end earlier, with an answer from what the model has
found so far rather than a timeout. Turn **Show replies as they're written** off on
the provider's page only for a server that can't stream: replies then appear only once they're whole, and a turn that runs out of tool rounds
fails instead of answering.

AI jobs run one at a time by default (`RAILS_AI_MAX_THREADS=1`), which suits a local model with one
slot; see [Where AI jobs run](#where-ai-jobs-run-sidekiq-lanes) before raising it.

### Improving local model accuracy

**Once the request fits in context, compare model quality before increasing the context window again.** A larger context window gives a model room for more information; it does not by itself establish that the model can use tools reliably or report financial data accurately.

In a [community report on December 9, 2026](https://discord.com/channels/1397639792258449498/1580054793710469183/1580281125174255728), Jay (`jaysbeekay`) described useful results asking financial questions and finding duplicates with a self-hosted model identified as `Qwen3.6:27b` and a small context window. In his experience, choosing a more capable model helped more than increasing context beyond roughly 4,096 tokens.

> [!NOTE]
> This is one person's experience, not a controlled benchmark or a recommendation that 4,096 tokens is sufficient for every Sure conversation. The model identifier is preserved as reported, not a verified download tag. Jay did not specify the exact allocated context, quantization, hardware, serving runtime, or Sure version. The report does not establish PDF, categorization, or hosted-provider compatibility.

When comparing local models:

1. **Check capacity first.** While the model is running, use `ollama ps` on the Ollama host to inspect `CONTEXT` and `PROCESSOR`. Allow room for instructions, tool definitions, conversation history, returned records, and the reply. Long conversations or large transaction results may still need more context. See [Ollama's context-length guide](https://docs.ollama.com/context-length); increasing context also increases memory requirements.
2. **Compare the same small task in fresh chats.** Start with one account and a short date range. Check returned names, balances, currencies, and transaction rows against Sure's pages. A plausible answer or a successful simple tool check is not enough to establish end-to-end accuracy.
3. **Try a more capable tool-calling model within your hardware budget.** Keep the prompt, data scope, and context allocation comparable so you can distinguish a model improvement from a configuration change. Judge accuracy and latency together; a larger model is not automatically the best fit.
4. **Record reproducible results.** Note the exact model tag, quantization, runtime and Sure versions, allocated context, prompt, and what was correct or incorrect. Use synthetic or redacted examples when sharing results, not personal financial records.

See [Testing and evaluation](#testing-and-evaluation) for more structured comparisons. Categorization scores are not a substitute for testing financial chat and tool use on your own workload.

## Providers

Every endpoint starts from a preset in [`config/ai/presets`](../../config/ai/presets), which fills in
the provider's URL, protocol, location and usual models. Any field you set replaces the preset's.
A model you add to a preset's endpoint takes the preset's defaults for what it can do; set them on
the model if it can do more or less.

<!-- ai:presets_doc -->
| Preset | Name | Protocol | Location | URL | Models it lists | Routes it fills | A model you add can |
|---|---|---|---|---|---|---|---|
| `anthropic` | Anthropic | anthropic | cloud | https://api.anthropic.com | `claude-sonnet-5-5`, `claude-haiku-5-5` | chat, bill_setup, extract_pdf: `claude-sonnet-5-5`; categorize, detect_merchants, enhance_merchants: `claude-haiku-5-5` | set per model |
| `cohere` | Cohere | compatible | cloud | https://api.cohere.ai/compatibility/v1 | none: add the server's | none | tools, streaming, structured_output |
| `gemini` | Google Gemini | compatible | cloud | https://generativelanguage.googleapis.com/v1beta/openai | none: add the server's | none | tools, vision, streaming, structured_output |
| `hermes` | Hermes | compatible | local | http://hermes:8642/v1 | none: add the server's | none | set per model |
| `jev` | Jev (TypeSafe) | jev | cloud | https://api.typesafe.ai | `jev-latest` | categorize: `jev-latest` | set per model |
| `jev_local` | Jev (self-hosted) | jev | local | your server's | none: add the server's | none | judge |
| `jev_opencode` | Jev (OpenCode Zen) | jev | cloud | https://opencode.ai/zen | `jev-1.13-free` | categorize: `jev-1.13-free` | judge, calibrated_confidence |
| `jev_openrouter` | Jev (OpenRouter) | jev | cloud | https://openrouter.ai/api/v1 | none: add the server's | none | judge |
| `llama_cpp` | llama.cpp | compatible | local | your server's | none: add the server's | none | streaming, structured_output |
| `lm_studio` | LM Studio | compatible | local | http://host.docker.internal:1234/v1 | none: add the server's | none | streaming, structured_output |
| `mistral` | Mistral | compatible | cloud | https://api.mistral.ai/v1 | `mistral-ocr-latest` | none | tools, streaming, structured_output |
| `ollama` | Ollama | compatible | local | http://host.docker.internal:11434/v1 | none: add the server's | none | streaming, structured_output |
| `ollama_cloud` | Ollama Cloud | compatible | cloud | https://ollama.com/v1 | `gemma4:31b` | none | tools, streaming, structured_output |
| `openai` | OpenAI | compatible | cloud | OpenAI's | `gpt-6.2-sol`, `gpt-6-luna`, `text-embedding-3-small` | chat, bill_setup, extract_pdf: `gpt-6.2-sol`; categorize, detect_merchants, enhance_merchants: `gpt-6-luna` | set per model |
| `openclaw` | OpenClaw | compatible | local | http://openclaw:18789/v1 | none: add the server's | none | set per model |
| `openrouter` | OpenRouter | compatible | cloud | https://openrouter.ai/api/v1 | none: add the server's | none | tools, streaming, structured_output |
<!-- /ai:presets_doc -->

Any other server that speaks OpenAI's chat completions API (Groq, Together AI, a gateway of your
own) works: under **Add provider**, choose **Set up a provider**, enter its address, then add its models with
what each can do.

### OpenAI

The `openai` preset uses OpenAI's Responses API, its vector stores for documents, and strict JSON
schemas. Reasoning models such as `gpt-6.2-sol`, `gpt-6.1-sol` and `gpt-6-luna` need the Responses API for
tools; `gpt-6.1-sol` doesn't support tool calling in chat completions, and `gpt-6.2-sol` rejects the
`none` reasoning effort. See OpenAI's [model documentation](https://developers.openai.com/api/docs/models/gpt-6.2-sol).
A regional OpenAI host (`us.api.openai.com`) is still OpenAI. Pricing:
[OpenAI pricing](https://openai.com/api/pricing/).

### Anthropic

The `anthropic` preset talks to Anthropic's Messages API directly. It serves chat (streamed), the
background features, bill setup and PDF imports (Claude reads the PDF itself).

- **The reply limit is always sent** (the Messages API requires one): the model's **answer limit**,
  4,096 tokens unless set. A reply that needs more is cut off, and on Claude 5 models thinking counts
  toward it. Background batches split and ask again; elsewhere, raise the limit if long answers come
  back incomplete.
- **Set the context window** (for example `200000`) so the chat's system prompt lists accounts and
  categories, background batches are sized to it, and long chats drop their oldest turns.
- **Structured output** uses Anthropic's native structured output, with the same schema OpenAI's
  strict mode gets; the JSON mode doesn't apply.
- **Bedrock, Vertex and proxies:** set the endpoint's URL to any server that speaks the Anthropic
  Messages API, such as a gateway in front of AWS Bedrock or Google Vertex AI, and name its models
  as that server does (for Bedrock, e.g. `anthropic.claude-sonnet-4-5-20250929-v1:0`). Sure sends
  the key as an Anthropic API key (`x-api-key`) and doesn't sign AWS or Google requests itself.

### Google Gemini

The `gemini` preset uses Google AI Studio's OpenAI-compatible API, which has a free tier. The
`openrouter` preset reaches Gemini through OpenRouter, with model names such as
`google/gemini-3.8-flash`; only OpenRouter round-trips Gemini's thought signatures across tool calls.

Models, as of December 2026: `gemini-4-argon` (flagship reasoning, 1M context), `gemini-3.8-flash`
(the best all-round choice, with reliable tool calling), `gemini-3.5-flash-lite` (cheap and fast,
for background categorization and merchants), `gemini-3.1-pro-preview` (complex analysis),
`gemini-2.5-flash` and `gemini-2.5-pro` (the previous generation).

### OpenRouter

One key for many providers' models, with OpenRouter's reported cost recorded on each call.
Claude through OpenRouter (`anthropic/claude-sonnet-4.5`, `anthropic/claude-haiku-4.5`) uses the
compatible protocol; for Anthropic's own API, use the `anthropic` preset.

### Jev (TypeSafe) for categorization

Jev is a decision model: it picks each transaction's category from your list and reports a
calibrated confidence, instead of generating text. It only categorizes. Add it from the `jev`
preset (TypeSafe's API), `jev_opencode` (Jev through OpenCode Zen, whose free model needs no key and
is there for a limited time), `jev_openrouter` (Jev through OpenRouter, with your OpenRouter key and
the model `~typesafe/jev-latest` or a version such as `typesafe/jev-1.14`) or `jev_local` (a server
on your own network), and put its model first in the Categories route.

- **Endpoints.** TypeSafe-style endpoints ending in `/v1/systemone` work (Sure adds that ending
  itself, and removes it from the address you save), including a self-hosted
  server and other hosted servers that speak the same protocol, such as Decision Models
  (`https://api.decisionmodels.io/v1/systemone`, model `s1-pro`; model list:
  https://decisionmodels.io/models). OpenRouter's free decisions model is
  `parallel/decisions-fast:free`.
- **Parallel requests.** Jev answers one transaction per request, so a batch runs as parallel
  requests: 8 at a time on TypeSafe's API, one at a time on a local server unless the provider's
  **Requests at once** says more.
- **Confidence threshold.** Only answers from TypeSafe's Jev are held back by the household's
  threshold (**Settings → AI features**, under Categories, a preview feature), since only its confidence has been
  checked. Other decision models' answers, and a self-hosted server's, always apply.
- **At most 254 categories.** Jev picks from at most 255 options, one of them "no category", so a
  household with more can't be categorized with Jev: its runs fail and say so.
- **Failover.** A model after Jev on the Categories route takes over only when Jev fails before
  answering. A rejected key or spent credit ends the run; start it again once it's fixed.
- **Usage.** Each Jev request is a row in Usage history, grouped per batch.

### Extra headers

Some gateways require custom headers (OpenRouter's `HTTP-Referer`, a gateway's project id). Set
them when you add a provider under **Not listed?**, later on any provider's page, or in the AI config
file. Jev servers are sent none.

A household can use its own key on a provider, so there are three sets:

| Box | Who fills it in | Sent with |
| --- | --- | --- |
| **Extra headers (JSON)** on the provider's page (`extra_headers:`) | Super admin | Every request, whoever's key it runs on |
| **Headers for the server's key only (JSON)** below it (`server_key_headers:`) | Super admin | Only requests on the server's key |
| **Extra headers (JSON)** under **Our key** on **Settings → AI features** | Household admin | Only that household's requests on its own key |

```yaml
extra_headers:
  x-opencode-session: "{session_id}"   # replaced with the chat's id, or the job's for background AI
  X-Gateway-Project: sure              # sent on every request, background jobs included
server_key_headers:
  X-KiloCode-OrganizationId: your-id   # not sent when a household uses its own key
```

- **Put your own account's headers in the second box,** such as `Authorization` or Kilo's
  `{"X-KiloCode-OrganizationId": "your-id"}`. In the first, they go out with a household's key too.
- A household on its own Kilo organization puts that organization's ID in its own box.
- If a household sets a header that's also in the first box, the first box's value is sent. Names
  ignore case.
- Household admins can't see that the server has headers.
- The second box isn't shown for an agent or a server on your own network, since households can't use
  their own key there.

- A value holding the literal `{session_id}` is filled with the chat's UUID on each chat request,
  so requests are attributable per conversation. Background features send the id of their job
  instead, so one PDF import's or one rule run's requests share a session. The model list, document
  search's embeddings and native OCR get only the static headers.
- Header values are plain strings, never shown again on the page.
- An `Authorization` header replaces the key on the model list, some checks, document search's
  embeddings and file stores. Chat and background AI always send the key.

## Routes, failover and households

**Settings → Server AI** holds everything the server's AI runs on:

- **Providers.** A cloud company, a server on your own network, or an agent. **Add provider** lists
  the presets in `config/ai/presets` and finds one by its name or by a model it brings. It asks only
  for what connecting needs; the name, timeout, JSON mode and other settings are on the provider's
  own page afterwards. A key is never shown back; leave the field as it is to keep it.
- **Add a model** loads the provider's own list. A model Sure knows is added with what it can do
  already filled in. For any other, choose **Set up** and say what it can do. If the list can't
  load, type the name.
- **Models for each feature.** Chat has a list of models, tried in order. Categories, Merchants,
  Bills and PDF import each have **Use chat's models**, which is on to begin with: they use the
  same models and thinking, and change when chat does. Turn it off to give a feature a list of its
  own. A model that can't do the feature is skipped. **Thinking** sets how much a model
  thinks for that feature, for models that can.
- **Chat replies** holds the time limit, the rounds of lookups and **Answer chat first**.

In the AI config file, each feature's own list is always the one used.

**Failover.** The first model is the normal choice. When it fails before answering (it's down, rate
limited, over its spending limit, or marked down after failed calls), the next one takes over. Chat
fails over only at the start of a turn, before the first piece of text; the reply then says which
model answered ("switched from" the first). A model that can't be reached is skipped by real calls
for a minute.

**Spending limits.** Each provider has a **monthly limit**: once that month's estimated
spend reaches it, its paid models stop until the 1st (UTC), and its models priced at $0 keep running.
A model with no price on the page or in RubyLLM's registry counts as paid, since its spend can't be
counted.

**A household's own models, keys and limit.** On **Settings → AI features**, a household admin can also:

- **Choose our own** models for any feature (except document search), from the server's and the
  household's, with their own order and thinking. **Use chat's models** works as it does for the
  server: it follows the household's chat models when it has its own, else the server's. **Use the
  server's models** goes back. A feature whose last model is removed stops: it never moves to the
  server's models by itself, which may send data somewhere the household didn't choose.
- **Add our key** to any outside provider the server lists (not one on your own network, or an
  agent). Every call the household makes to it then uses that key, document search included, and it
  pays for them. A saved key is checked on an AI worker. The household can then add models of its own
  there, picked from the provider's list; they always run on its key. **Edit** corrects a model's price
  or what it can do, and keeps its place in lists.
- Set **our limit** on what its own keys may spend each month.

**To enter a key for someone else,** such as a parent who shares your server, a super admin can act as
them:

1. Open any page with `?admin=true` at the end of its address. A bar appears at the top.
2. Enter that person's user ID and choose **Request Impersonation**. They must be an admin of their
   household. No page shows the ID; to find it:
   `docker compose exec web bin/rails runner 'puts User.find_by(email: "them@example.com").id'`.
3. They sign in and choose **Approve**.
4. Choose their session in the bar, then **Join**. On **Settings → AI features**, enter the key under
   **Our key**.
5. Choose **Leave** when you're done.

**With one household**, these are the server's own settings, so AI features shows the server's models
instead, and hides the household's keys and limit. They appear for both households when another
joins, and nothing the first one runs changes.

A super admin sets each household's limit on the server's keys on **Settings → Server AI**, under
Household limits. It shows each household's spend on the server's keys, never its own keys or spend.
Deleting a provider or model also deletes the household keys, models and places in lists that need it;
the delete dialog says how many, and **Settings → Debug logs** records it. Renaming a provider in the AI
config file counts as deleting it.

**Which AI features are available** is decided in one place, from the same configuration: a page,
button, rule action or MCP tool appears only when a configured model can do the work. For example,
**Enhance merchants** appears on an install with only an Anthropic key, as merchant enhancement runs
on Anthropic too.

### Turning AI features on (consent)

Each household decides which AI features send its data. A family admin has a switch for Chat, Categories, Merchants, Bills and PDF import on **Settings → AI features**, and one for document search on **Settings → Documents**. While a feature is off, its row says what turning it on would send, and to which providers, including those used only when the first is down. A switch applies at once.

- **A new household starts with every feature off.** At onboarding, an admin who is the household's only member and chooses AI also turns every feature on, if the server has a model and none of them is on yet; the step says so and lists what each sends. In a household with other members, each person's answer covers only their own account, and the admin turns features on in Settings. Nothing at onboarding turns a feature off.
- **Categories and Merchants run from a rule.** Turning one on adds a rule for new transactions, after the household's other rules, or turns the existing one back on if it was off. If the rule is later turned off or deleted, the row says so and offers to start it. Turning the feature off leaves the rule alone.
- **Categories and Merchants also have the switch on their own pages.** A panel at the top of **Settings → Categories** and **Settings → Merchants** shows, in rule order, everything that fills them in: the household's rules, what Sure learned from its history (no AI, on this server) and AI. **Tune** there opens the settings for learning from history, which used to be **Settings → Classifier**.
- **A feature with no model that can do it has no switch**, unless it's already on, so it can always be turned off.
- **Members also need their own AI switch** for chat, bills and document search. PDF import doesn't: uploading the PDF is the request.
- **An admin can turn AI off for one member or guest**, in the page's Members section. That stops chat, bill suggestions, PDF import and document search for them, and removes the chat sidebar. The chat page tells them an admin did it. Background features still cover their transactions. Allowing them again restores their own choice; an admin can't turn AI on for someone, and admins themselves can't be turned off.
- **Members are emailed** when Categories or Merchants is turned on, because those run in the background on everyone's transactions.
- **Consent covers what the feature sent when it was turned on.** A release whose feature sends more pauses it until an admin chooses **Allow**; one that sends less doesn't. Changing to another provider doesn't ask again: the row names whoever gets the data.
- **Documents** decides indexing on its own: turning it on indexes the statements already stored, whoever uploaded them. Turning it off stops indexing and search, and deletes nothing already indexed.
  - **What it sends depends on where documents go:** text chunks to an embedding model, whole files to a vector store such as OpenAI's. Moving between the two asks the household again.
  - **A new embedding model or store** deletes nothing, nor does a household's own key on a vector store such as OpenAI's (the store lives in that key's account; a new key on an embedding model needs no re-index). Documents indexed before are listed on **Settings → Documents** and aren't searched until an admin chooses **Re-index here** (each kept file is sent again, and its older copy is deleted once the new one is made) or **Delete older copies**.
  - **Files kept after indexing:** **Keep uploaded documents** (off by default) keeps an upload's file so it can be re-indexed later; **Keep statement files** (on by default), when off, drops a statement's file once it's indexed and its import is final. A dropped file can't be downloaded, read again or re-indexed; the vault says "File not kept". Neither switch changes files already stored.
- **Compare with a second model** is a switch under Categories, shown when the server has a comparison model (the `shadow_categorize` route). With it on, a share of the household's categorization runs also goes to that model, and the row shows how often the two agree. Its answers are never applied. The model and the share are set on **Settings → Server AI**, under Categories, or in the same row when the server has one household.
- **Upgrading** keeps what ran before: background rows are on where an active admin had AI on, a member's rows where anyone in the household had it on, and shadow comparisons where the household had a shadow rate. The shadow rate is now the instance's: an instance with one household keeps that household's rate; with several, it starts at 0, so set it on **Settings → Server AI**, under Categories.
- **Tracing:** with Langfuse keys set (content mode), every page where AI is turned on or set up, and
  the email about it, says prompts and replies may also be logged there, and names the host. RubyLLM's
  metrics (`OTLP_ENDPOINT`) carry no prompts, so nothing is said about them.

## The AI config file

Sure keeps its AI configuration in the database: endpoints (where requests go, with their keys),
the models each one serves, each feature's route and the instance's AI settings. The web and every
worker read the same rows. With `AI_CONFIG` set on the workers that run the `ai` and `ai_chat`
capsules, a YAML file fills them instead of the pages, for an instance whose configuration lives in
version control or a Kubernetes ConfigMap.

**Start from [`config/ai.example.yml`](../../config/ai.example.yml)**, shipped with each release as
`ai.example.yml` beside the compose files. Every line of it is a comment: `# ` lines are
configuration, covering every endpoint, model and route field and every setting, and `## ` lines
explain what uncommenting each part does, for a person or a coding agent editing it. As shipped it
does nothing. [`compose.example.ai.yml`](../../compose.example.ai.yml) mounts it on the worker at
`/rails/config/ai.yml`, with `AI_CONFIG` commented out beside it, so the settings pages work and the
file's whole structure is there to read.

A short file:

```yaml
endpoints:
  - name: gpu
    preset: llama_cpp
    base_url: http://llm:8080/v1
    models:
      - name: qwen3-8b
        capabilities: [tools, streaming, structured_output]
        context_window: 32768
  - name: anthropic
    preset: anthropic
    api_key: ${AI_KEY_ANTHROPIC}

routes:
  chat:       [anthropic/claude-sonnet-5-5]
  categorize: [gpu/qwen3-8b, anthropic/claude-haiku-5-5]

settings:
  vector_store_backend: pgvector   # with qdrant, QDRANT_URL and QDRANT_API_KEY stay environment variables
  ai_local_chat_first: false       # "Answer chat first" on Settings → Server AI
```

**What setting `AI_CONFIG` does**, at the next start of the AI workers:

- **The file owns every instance-wide AI value.** Server AI and the server's part of Documents
  become read-only and say where the configuration comes from. What households choose on AI features is
  never in the file.
- **Endpoints are matched by name.** An endpoint or model the database has and the file doesn't is
  deleted, with the household keys, models and route entries on it; **Settings → Debug logs**
  records how many. To keep what the pages set up, start from the export below.
- **`routes:` is the whole routing:** a feature the file doesn't route has no AI.
- **A file that doesn't load stops the worker**, naming the line: a YAML error, an unknown key, a
  route naming a model no endpoint lists, or a `${VAR}` that isn't set. A file of only comments
  doesn't load either. The configuration already in the database stays.
- **Keys come from the environment** as `${VAR}`, on the AI workers only; the web reads the rows.
- **Changes take effect when the AI workers restart.** A restart with an unchanged file writes
  nothing. Unsetting `AI_CONFIG` hands the configuration in the database back to the pages,
  unchanged.

**Writing a file from what you have.** On an AI worker, run

```sh
bin/rails ai:export_config > ai.yml
```

It prints the configuration the database holds now as a config file, with each secret
replaced by a placeholder that a comment at the top lists: `${AI_KEY_<ENDPOINT>}` for a key,
`${AI_HEADER_<ENDPOINT>_<HEADER>}` for an extra header's value (`${AI_SERVER_KEY_HEADER_…}` for one sent
only with the server's key), and `${AI_URL_<ENDPOINT>}`
for a base URL holding a password or a query. Keys saved only on the pages aren't anywhere else, so to get
their values too, run

```sh
bin/rails ai:export_config -- --with-secrets > ai.yml
```

which also writes each variable and its value to `.env.ai_config_secrets` (readable only by
its owner, and ignored by git and Docker builds). Move them into your secret store and then
delete it, or keep it as the workers' `env_file:`: in that case it is where the keys live, so
keep it, and back it up as you would a secret store. Mount `ai.yml`, point `AI_CONFIG` at it, and
remove any old AI variables.

With Docker Compose, run the tasks in the worker: `docker compose exec -T worker bin/rails
ai:export_config > ai.yml` writes `ai.yml` on the host. The secrets file is written inside the
container, so copy it out and delete it there. Name your compose file with `-f` when it isn't
Compose's default, as in `docker compose -f compose.ai.yml exec …`:

```sh
docker compose exec -T worker bin/rails ai:export_config -- --with-secrets > ai.yml
(umask 077 && docker compose cp worker:/rails/.env.ai_config_secrets .env.ai_config_secrets)
docker compose exec worker rm /rails/.env.ai_config_secrets
```

With the Helm chart, put the file in a ConfigMap, mount it with `worker.extraVolumes` and
`worker.extraVolumeMounts`, and set `AI_CONFIG` and the keys in the worker's environment; see the
chart's [README](../../charts/sure/README.md#ai-configuration).

## Documents, PDF import and the external assistant

### Vector store (document search)

Sure's AI assistant can search documents that have been uploaded to a household's vault. Documents
are indexed in a **vector store**, and the assistant's `search_family_files` tool retrieves the
passages relevant to a question.

**Settings → Documents** sets it up, under **For this server**: the **store**, the one **embedding model**
document search uses, and its **match score**. Below them is the **provider** behind the choice, with its
address, key and monthly limit. It's the same provider **Server AI** lists, so a change here also applies
to anything else that uses it. **Add a model or provider** sets one up without leaving the page.

| Store | Where vectors are kept | Needs |
| --- | --- | --- |
| **pgvector** (this database) | A chunks table per vector size in PostgreSQL | The `pgvector/pgvector:pg18-trixie` image instead of `postgres:18`, and an embedding model |
| **OpenAI** | OpenAI's vector stores, which get whole files, and chunk, embed and search them | A provider that keeps documents (the `openai` preset) |

Sure can't use Qdrant yet: a server set to it indexes nothing, and the page asks for another store.

There's one model and no fallback: vectors from two models can't be searched together. With none,
document search is off.

- **pgvector.** The image is a drop-in replacement: both are PostgreSQL 18 images and share the
  `/var/lib/postgresql` volume layout; to move an existing PostgreSQL 16 database, see
  [PostgreSQL major version upgrades](docker.md#postgresql-major-version-upgrades). Sure enables the
  `vector` extension and creates the chunks table (`vector_store_chunks_<size>`) when it first
  indexes a document, provided the database user has permission. If the page says the
  extension is available but not enabled, connect as the PostgreSQL superuser and run
  `CREATE EXTENSION vector;`.
- **Embedding dimensions** must match the model (`mxbai-embed-large` uses 1024;
  `gemini-embedding-2-preview` 3072). Sure doesn't ask the model for a size (some refuse it); a
  model of another size starts a new chunks table rather than failing.
- **The threshold is a setting per embedding model**, default 0.3, calibrated on OpenAI's store (a
  relevant hit scored 0.84, wrong ones 0.14–0.17). pgvector's scores depend on the model: in
  testing, unrelated text scored 0.47 on `gemini-embedding-001` and 0.77 on
  `granite-embedding-small-english-r2`, so 0.3 rarely filters there. It's a score cutoff, not a
  guarantee.
- **A new embedding model or store deletes nothing.** Vectors from different models aren't
  comparable, so Sure starts a new store for each household. Documents indexed with the earlier
  model aren't searched until each household's admin re-indexes or deletes them on **Settings →
  Documents**, which needs the document's file kept. A chunks table no household
  uses any more can be dropped once its documents are re-indexed or deleted.
- **Embeddings go through the same HTTP stack as every other AI call** (proxy, retries, usage rows
  under `embed` and `search_documents`). OpenAI's vector store embeds files and queries on its side,
  so that backend records no `search_documents` embedding row.
- **OpenAI vector store:** documents show *processing* until OpenAI has indexed them, and
  *unreadable* when the index is empty (a scan: OpenAI's file search reads text layers only).
  Removing a document deletes its file from OpenAI's Files API; if that fails, the local row and the
  store attachment are kept, so retrying the removal can find and delete the file. Deleting a
  household removes its store on a best-effort basis. **Files left behind by a household deletion,
  or documents removed before the AI plumbing's documents release, can't be traced to a row and
  stay in your OpenAI account**: check the cleanup warnings, then list them in OpenAI's dashboard
  (Storage → Files, purpose `assistants`). Delete only files you can confirm nothing uses any more:
  an unfamiliar name doesn't make a file an orphan, as it may belong to a current Sure document or
  another app. When you can't tell, leave it.
- **Files that can't be read:** a scan with no text, or a damaged file, is recorded as *unreadable*
  on either store and isn't offered for indexing again. Uploading it again, or changing the store or
  embedding model and re-indexing, tries again. When indexing fails for another reason, such as a
  server that's down, **Settings → Documents** says so, and **Re-index here** retries.
- **Who triggers indexing.** New statements uploaded directly to the vault are indexed only if the
  uploader's AI switch is on (checked again when the indexing job runs). Indexing triggered by an
  explicit PDF import doesn't depend on that switch.

Supported file types: `.pdf`, `.txt`, `.md`, `.csv`, `.json`, `.xml`, `.html`, `.css`, `.js`, `.rb`,
`.py`, `.docx`, `.pptx`, `.xlsx`, `.yaml`, `.yml`, `.log`, `.sh`.

**Privacy.** On OpenAI's store, document content goes to OpenAI for indexing and search. On
pgvector, chunks stay in PostgreSQL, and their text goes to the embedding model's endpoint, which
may be local or remote.

From the Rails console:

```ruby
VectorStore.configured?          # => true / false
VectorStore.adapter.class.name   # => "VectorStore::Pgvector"
```

### PDF import

Sure reads an uploaded PDF in one of four ways, then checks what the model returned:

| Way | When | Sent to the provider |
|---|---|---|
| **PDF** | The model reads PDFs natively (Anthropic, OpenAI's own API) and the file is within the provider's inline limit: at most 100 pages, and 32 MiB on OpenAI or 23.25 MiB (24,379,392 bytes) on Anthropic, whose 32 MB request limit must also hold the file's base64 encoding | The PDF file itself |
| **Text** | The PDF has a text layer | The text layer, a batch of pages at a time |
| **Images** | The model reads images (**Vision**) | Each page as a 150 dpi image at high detail |
| **OCR** | The PDF import route has a model with **OCR** | Each page as an image to the OCR model, then its transcription to the text model |

- **PDF import needs a model with structured output on its route.** A model without **Vision**
  imports PDFs with a text layer as text; a scan is refused and fails with the reason. The provider's
  check says when the server doesn't take images for the model.
- **Auto, the default, tries them in that order**, skipping a way the model can't do. A scan with no
  text layer is never sent as empty text. The next statement for the same account and model starts
  from the way that last passed.
- **"Read as"** on the upload form, and on the chat tool, picks one way. A way the model can't do is
  greyed out with the reason. An import can be **read again** another way before anything is
  published.
- **OCR models.** Add an OCR model to the PDF import route beside the text model: a local model such
  as Unlimited-OCR-2 on llama.cpp, read through chat with its **OCR prompt** (`unlimited_ocr_2`, or
  `markdown` for a general vision model), or Mistral's and Cohere's OCR services (their presets).
  Cohere's OCR (`parse-v5.0`, one page image per request) has been tested live; Mistral's hasn't. A
  llama.cpp OCR model needs `--special` so its table tags reach Sure.
- **Pages are batched.** Transaction extraction batches pages across a long statement once the
  document has been classified as a statement. Classification reads at most three batches before
  giving up, so a document it doesn't recognize as a statement may not have every page read.
- **Checks.** Every statement extraction is checked without knowing the answer: the opening balance
  plus every row makes the closing balance (using the balances printed in the text when they're
  found, or those the model reported for an image-only scan). Amount and date checks run only when
  source text is available — a text layer or an OCR transcription — so every amount appears in that
  text and most dates match the date printed next to their amount. When Auto's extraction fails, it
  tries the next way. If none passes, the best one is kept and flagged: the import shows which
  checks failed, and publishing asks for confirmation. The date check is a heuristic tuned on two
  statements.
- **Pages are rendered by `pdftoppm`** (poppler-utils, in the Docker image) in a child process with
  an empty environment, a 30-second timeout, CPU and memory limits, and a page range; a page over 25
  million pixels is refused. A missing `pdftoppm` shows as such on **Settings → Server AI**.
- **OpenAI-compatible servers never get the PDF file itself**: llama.cpp and Gemini's compatible API
  refuse it, and OpenRouter charges to parse it.

### External AI Assistant

Instead of the chat route's models, a household can hand chat to an **external AI agent**. The agent receives the conversation, can call back to Sure's financial data via MCP, and streams a response.

This is useful when:
- You have a custom AI agent with domain knowledge, memory, or personality
- You want to use a model Sure has no protocol for (the agent translates)
- You want to keep LLM credentials and logic outside Sure entirely

The external assistant handles **chat only**. The background features keep using their own routes, so an instance with only an agent has no categorization or merchant detection.

**Setting it up:**

1. Go to **Settings → Server AI → Add provider** and choose **Hermes** or **OpenClaw** (also for AlphaClaw), or **Set up an agent** for any other
2. Enter its address and key, then choose its model from the list it offers
3. Give it a connection back to Sure, so it can look things up (see [MCP Callback Endpoint](#mcp-callback-endpoint), and its own access on **Settings → Connected agents**)
4. Each family that should use it turns on **Let &lt;agent&gt; answer chats** on **Settings → AI features**

With several agents, the first answers and the next takes over if it's down. Their order is on **Settings → Server AI**. Who may use an agent, and which of OpenClaw's agents answers, are on the agent's own page.

In the AI config file, it's an endpoint with `agent: true` and `agent_settings:`; the commented `ai.example.yml` has one for the AI compose's OpenClaw, which shares `OPENCLAW_GATEWAY_TOKEN` with the gateway. Set that token to a long random value: unset, the gateway accepts `changeme` and the file doesn't load. An endpoint saved before (from `EXTERNAL_ASSISTANT_TOKEN`) keeps the token it saved, so when the gateway's token changes, enter the new one on its page too, then send a chat to check.

#### How it works

1. A member sends a message in Sure's chat.
2. Sure sends the conversation to the agent (OpenAI chat completions format: `POST` with a `messages` array).
3. The agent processes it using whatever LLM, tools, or context it needs, and can call Sure's `/mcp` endpoint for financial data and actions.
4. The agent streams the response back as Server-Sent Events (`choices[0].delta.content` chunks, then `data: [DONE]`).

On OpenClaw, each Sure chat is its own session (`x-openclaw-session-key: sure-chat-<chat id>`), with the agent named in `x-openclaw-agent-id`. Hermes gets its session in `X-Hermes-Session-Id`; for any other agent, add the header it reads under **Extra headers**, with `{session_id}` as the value. The model name is sent as the `model` routing value, such as `openclaw/main`; it selects an agent, not the LLM behind it. An agent's first answer in a new session can take minutes on a local model, so a turn waits as long as the agent's own timeout, or the chat turn timeout if that is longer. An agent added on the pages or from the OpenClaw or Hermes preset waits 15 minutes; one written out in an AI config file waits 60 seconds unless it sets `timeout_seconds`. An authentication or endpoint failure comes from the gateway: check its response and logs when Sure reports an HTTP error.

#### MCP Callback Endpoint

Sure exposes a [Model Context Protocol](https://modelcontextprotocol.io/) (MCP) endpoint at `/mcp` so your external agent can call back and query financial data. This is how the agent accesses accounts, transactions, balance sheets, and other user data.

**Protocol:** JSON-RPC 2.0 over HTTP POST

**Authentication:** Bearer token via `Authorization` header

Sure supports both:

- OAuth bearer tokens issued through its discovery and registration endpoints (`/.well-known/oauth-protected-resource`, `/.well-known/oauth-authorization-server`, `POST /register`)
- Static bearer tokens configured with `MCP_API_TOKEN` and `MCP_USER_EMAIL`

**Static-token environment variables:**
```bash
MCP_API_TOKEN=your-secret-token    # Bearer token the agent sends to authenticate
MCP_USER_EMAIL=user@example.com    # Email of the Sure user the agent acts as
```

The agent must send requests to `https://your-sure-instance/mcp` with:
```http
Authorization: Bearer <access-token>
Content-Type: application/json
```

For OAuth clients, `<access-token>` is the issued Doorkeeper bearer token. For static-token clients, it is the configured `MCP_API_TOKEN`.

**Supported methods:**

| Method | Description |
|--------|-------------|
| `initialize` | Handshake, returns server info and capabilities |
| `tools/list` | Lists available tools with names, descriptions, and input schemas |
| `tools/call` | Calls a specific tool by name with arguments |

**Available tools** (exposed via `tools/list`): the `/mcp` endpoint serves the
same registry as the builtin assistant. See the canonical tool tables in
[mcp.md](mcp.md#available-tools), which also cover the preview tools.

**Example: list tools**
```bash
curl -X POST https://your-sure-instance/mcp \
  -H "Authorization: Bearer $MCP_API_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

**Example: call a tool**
```bash
curl -X POST https://your-sure-instance/mcp \
  -H "Authorization: Bearer $MCP_API_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_accounts","arguments":{}}}'
```

#### OpenClaw Gateway Example

[OpenClaw](https://github.com/openclaw/openclaw) is an AI agent gateway that exposes agents as OpenAI-compatible endpoints. `compose.example.ai.yml` runs one with `--profile external-assistant`. Add it as an agent endpoint with the URL `http://openclaw:18789/v1` (or `http://your-openclaw-host:18789/v1`), the gateway's token as its key, and the agent's name under **Which agent**.

**OpenClaw setup requirements:**
- The gateway must have `chatCompletions.enabled: true` in its config
- The agent's MCP config must point to Sure's `/mcp` endpoint with the correct `MCP_API_TOKEN`
- With OpenClaw 2026.11 and a smaller model, show the model Sure's tools directly. Tool Search, on by default, keeps MCP tools out of the prompt until the model searches for them; a model that doesn't search answers that it has no Sure tools. Turning it off alone adds every OpenClaw tool too, which can overflow a 64k context, so keep only a minimal set besides:

  ```json5
  tools: { profile: "minimal", alsoAllow: ["bundle-mcp"], toolSearch: false }
  ```

  To check, start a new OpenClaw session (an old one repeats its earlier answers) and look for `tools/call` requests to `/mcp` in Sure's log.
- Through Pipelock's MCP proxy, use Pipelock 3.7 or later. Earlier versions answer Sure's `405` to the optional `GET /mcp` stream with a `502`.

**Kubernetes in-cluster example** (agent in a different namespace): the URL uses Kubernetes DNS, `http://my-agent.my-namespace.svc.cluster.local:18789/v1`.

##### Giving the agent a long-term memory of its own

An external agent can do more than answer questions about the current balance:
with its own repository behind it, it can maintain a document-backed history of
a family's wealth, where every figure traces back to the statement it came from.

That is a two-install shape — Sure as the system of record, the agent harness as
the model and the compiler — rather than a feature inside Sure. Sure exposes a
set of preview MCP tools for it (the Statement Vault, coverage gaps, and
valuations that require a source citation).

See [Wealth history with an external agent harness](../llm-guides/wealth-agent-harness.md)
for which side owns what, and [the blueprint](../llm-guides/wealth-blueprint.md)
it implements.

#### Security with Pipelock

When [Pipelock](https://github.com/pipelab-org/pipelock) is enabled (`pipelock.enabled=true` in Helm, or the `pipelock` service in Docker Compose), Sure configures two mediated routes:

- **Outbound** (Sure -> agent): routed through Pipelock's forward proxy via `HTTPS_PROXY`
- **Inbound** (agent -> Sure /mcp): routed through Pipelock's MCP reverse proxy (port 8889)

The MCP reverse proxy scans readable MCP traffic for prompt injection, DLP violations, and tool poisoning. The forward proxy applies tunnel-level controls to HTTPS, but the default examples don't enable TLS interception and can't scan encrypted bodies. The external agent doesn't need Pipelock installed.

If you need audit evidence, configure Pipelock's flight recorder as described in [Pipelock signed action receipts](pipelock.md#signed-action-receipts). Enabling Pipelock adds the mediated routes, while receipts require mounted evidence storage plus a receipt-signing key.

**`NO_PROXY` behavior (Helm/Kubernetes only):** The Helm chart's env template sets `NO_PROXY` to include `.svc.cluster.local` and other internal domains. This means in-cluster agent URLs (like `http://agent.namespace.svc.cluster.local:18789`) bypass the forward proxy and go directly. If your agent is in-cluster, its traffic won't be forward-proxy scanned (but MCP callbacks from the agent are still scanned by the reverse proxy). Docker Compose deployments use a different `NO_PROXY` set; check your compose file for the exact values.

**`mcpToolPolicy` note:** The Helm chart's `pipelock.mcpToolPolicy.enabled` defaults to `false`. Pipelock rejects an enabled tool policy with no rules, so the chart ships it off by default. To turn it on, define at least one rule and set `enabled: true`:

```yaml
# Helm values
pipelock:
  mcpToolPolicy:
    enabled: true
    action: warn
    rules:
      - name: example
        toolPattern: "^shell$"
        action: block
```

See the [Pipelock documentation](https://github.com/pipelab-org/pipelock) for tool policy configuration details.

#### Network Policies (Kubernetes)

If you use Kubernetes NetworkPolicies (and you should), both Sure and the agent's namespace need rules to allow traffic in both directions.

> [!WARNING]
> **Port number gotcha:** Kubernetes network policies evaluate **after** kube-proxy DNAT. This means egress rules must use the pod's `targetPort`, not the service port. If your agent's Service maps port 18789 to targetPort 18790, the network policy must allow port **18790**.

**Sure namespace egress** (Sure calling the agent):
```yaml
# Allow Sure -> agent namespace
- to:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: agent-namespace
  ports:
    - protocol: TCP
      port: 18790  # targetPort, not service port!
```

**Sure namespace ingress** (agent calling Sure's pipelock MCP reverse proxy):
```yaml
# Allow agent -> Sure pipelock MCP reverse proxy
- from:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: agent-namespace
  ports:
    - protocol: TCP
      port: 8889
```

**Agent namespace** needs the reverse: egress to Sure on port 8889, ingress from Sure on its listening port.

## Where AI jobs run (Sidekiq lanes)

AI work runs in the Sidekiq `worker`, in capsules of its own, so a slow model can't hold up syncs, balance recalculation and scheduled jobs. Each AI feature has a lane, and each lane a queue. The capsules are defined in `config/sidekiq.yml`:

| Capsule | Queues | Threads | Jobs |
|------|--------|---------|------|
| default | `scheduled`, `high_priority`, `medium_priority`, `low_priority`, `default` | `RAILS_MAX_THREADS - RAILS_AI_MAX_THREADS` (3 - 1 = 2) | syncs, balances, rules, imports, scheduled jobs |
| ai_chat | `ai_interactive` | `RAILS_AI_MAX_THREADS` (default `1`) | chat |
| ai | `ai_prompt` and `ai_background`, in turns (prompt first if you turn that on) | `RAILS_AI_MAX_THREADS` (default `1`) | PDF processing and document indexing (`ai_prompt`); auto-categorization, merchant detection and enhancement (`ai_background`) |

- `RAILS_MAX_THREADS` sizes the worker's database pool, as before, and is split between the default and `ai` capsules. It must be greater than `RAILS_AI_MAX_THREADS` (so at least `2` by default): a capsule with 0 threads stops the worker from starting ("Concurrency of 0 is not supported"). The `ai_chat` threads come on top; each holds a database connection only for each query, so the pool doesn't usually need to grow. Puma reads the same variable, so if you lower it for the web service to save memory, set the worker's separately.
- **`RAILS_AI_MAX_THREADS=0`** (or a negative value) leaves both AI capsules out of that worker. With several workers sharing one local model host, set it on all but one, so one worker sends that host its AI work.
- **Chat has its own threads,** as many as `RAILS_AI_MAX_THREADS`, so it never waits for a background job's thread. With **Answer chat first** turned on, it goes first at a local model too (next point).
- **With Answer chat first turned on, a local model host takes requests in lane order.** Each worker asks a llama.cpp server how many slots it has (`/props`) and sends it at most that many AI requests at once, or the endpoint's parallel requests (one by default) for another server. A PDF import or document waits for a slot; a background job that finds none free runs again a few seconds later, and a chat or another interactive request interrupts background work, which is sent again afterwards; a request interrupted twice then runs to its end. The interrupted request's work is lost, and llama.cpp stops reading a long prompt only between batches, so a chat can wait for one batch. With two or more slots, one is kept for interactive requests. Local requests give up connecting after 10 seconds, so a host that's off doesn't hold a slot. Through an HTTP proxy, an interrupt frees the server only if the proxy also closes its connection to it, and a dead host answers only after the proxy's own timeout, so put local model hosts in `NO_PROXY`. Each worker process keeps its own count, so use one worker process with this setting. With the setting off (the default), Sure sends local requests as they come and the server queues them itself.
- **Prompt and background work take turns.** The `ai` capsule picks between `ai_prompt` and `ai_background` at random on each fetch, so a long PDF backlog can't stop categorization. For a household running a local model on its own hardware, **Answer chat first** under **Settings → Server AI** (or `ai_local_chat_first: true` in the AI config file) runs waiting PDF imports and document indexing before background work instead; background work then waits while any prompt work is queued. It also makes **Stop** in chat close the request to the model at once, which frees the model server; without it, a Stop shows at once but the request ends when the model sends its next piece of text. Neither interrupts the AI job already running. Auto-categorization, merchant-detection and merchant-enhancement jobs run one batch each, of at most the model's **items per call** (default `25`), fewer if the batch doesn't fit the context window, and enqueue the rest at the back of the queue, so a large run takes turns with other households' work; PDF import and chat jobs can make several calls. With one AI thread, a PDF import waits behind the AI job already running.
- **Waiting isn't failing:** a chat still in the queue, or waiting for its model host, shows "Thinking ..." and isn't given up on: the time limit counts from when its job starts. A message whose job never started is queued again after a minute, and after ten minutes the chat offers Retry instead.
- **Chat reservation:** with **Answer chat first** turned on, while you click into or type in the chat box, and chat's model is local, that host starts no new PDF or background AI request for 60 seconds, so your message reaches the model next. PDF requests wait, and background jobs come back later; a request that is already running isn't interrupted until you send the message, which also ends the hold. Back-to-back holds stop after 15 minutes and resume 60 seconds later, so background AI work gets a turn. While work is put off, a bubble above the chat box shows the countdown, or says one is still finishing. A cloud model holds nothing. With an external assistant, whose own models may be on any of your local model hosts, typing and the assistant's whole answer hold new background requests off all of them; PDF requests still start, and a request or a local Jev batch already running finishes first. With the setting off, nothing is held.
- **One AI thread suits a model that serves one request at a time,** such as a local model on CPU: background calls then run back to back, keeping the model's prompt cache warm. If your provider serves requests in parallel (hosted APIs, or a local server with several slots), raise `RAILS_AI_MAX_THREADS`, and `RAILS_MAX_THREADS` by the same amount so the default capsule keeps its threads. It also sets how many chats the worker answers at once, external assistant chats included. An agent that answers one chat at a time, such as OpenClaw on one local model, gains nothing from more: the next chat only waits in the agent instead of in the queue, with its time already running.
- **The worker must load `config/sidekiq.yml`,** as `bundle exec sidekiq` does by default. A worker started with its own queue list (`sidekiq -q …`, a custom Helm `worker.command`) doesn't get the AI capsules. If no worker polls `ai_interactive`, `ai_prompt` and `ai_background`, **System health** (`/admin/system_health`) and the site-wide banner report "No worker is processing the AI queues", and the chat page warns that responses may not be delivered. Keep `-C config/sidekiq.yml`; adding `-q ai_interactive -q ai_prompt -q ai_background` also works, but AI jobs then share that worker's threads, and chat has no threads of its own.
- **System health:** AI backlog doesn't count towards "queue backed up" (a large merchant-detection run can queue for hours), but "Oldest job age" still includes it. Check the queue table or `/sidekiq` to see which queue is waiting.
- **Large batches:** Sure doesn't limit a model's items per call. A batch is cut to fit the model's context window (minus its answer limit and the prompt itself), and a batch that still overflows, or whose answer stops at the answer limit, is halved and sent again. A model with no context window set is capped by its items per call alone; on Anthropic, raise the answer limit with the batch size so fewer answers get cut.

Queue and job-class changes from earlier releases, and what a custom `sidekiq.yml` needs, are in the
[upgrade notes](../releases/upgrades/next.md).

## Tracing, usage and costs

### Tracing modes: content or metadata

AI calls made through Sure's AI transports are traced in one of two modes, never both. Health
checks aren't traced in either: they carry no household data. **System health → AI**
shows the web process's mode and the host that gets the traces, and each worker's mode. The mode
follows the variables you set:

| You set | Mode | What leaves the server |
|---|---|---|
| `LANGFUSE_PUBLIC_KEY` and `LANGFUSE_SECRET_KEY` | `content` | Prompts, outputs, token usage, the model and endpoint, Sure's error class, and the job's correlation id as the Langfuse session |
| Only `OTLP_ENDPOINT` (and `OTLP_HEADERS` for authentication) | `metadata` | Model, settings, finish reason, token counts and latency, as OpenTelemetry spans to any OTLP backend (Langfuse, Tempo, Jaeger, OpenObserve). No prompts, tool results or answers |
| Both | `content`, with a warning in the log | As `content` |
| Neither | off | Nothing |

```bash
# metadata mode: cost and latency without sending financial data to a tracing backend
OTLP_ENDPOINT=https://otel.example.com/v1/traces
OTLP_HEADERS=Authorization=Basic%20${OTLP_BASIC_AUTH}
```

`OTLP_HEADERS` uses the OpenTelemetry form, `key=value` pairs separated by commas, with values
URL-encoded. In `metadata` mode traces lose the endpoint name, Sure's error class and errors
raised before a request is sent. Tracing variables are set on both `web` and `worker`, and read at
start.

### Langfuse

[Langfuse](https://langfuse.com/) is an open-source LLM observability platform. Create an account
at [Langfuse Cloud](https://cloud.langfuse.com/) or [self-host it](https://langfuse.com/docs/deployment/self-host),
then set its keys on `web` and `worker` and restart both:

```bash
LANGFUSE_PUBLIC_KEY=pk-lf-...
LANGFUSE_SECRET_KEY=<your-secret-key>
LANGFUSE_HOST=https://cloud.langfuse.com  # or your self-hosted URL
```

Sure sends completed observations through Langfuse's v4 OpenTelemetry ingestion path. See the
[Langfuse notes](langfuse.md#langfuse-v4) before upgrading an existing project.

Each trace is named `<feature>.<call>`: `chat.converse` for a chat turn, `categorize.generate`
(`categorize.judge` on Jev), `detect_merchants.generate`, `enhance_merchants.generate`,
`bill_setup.generate`, `extract_pdf.generate` and `extract_pdf.ocr`, and `embed.embed` and
`search_documents.embed` for documents. Chat turns share the chat's session id, and user ids are
hashed before they're sent. Keys and tokens are masked, but content mode sends prompts and answers
as they are: a chat message or a transaction can name a person or hold an email address. For the
most privacy, self-host Langfuse, or use `metadata` mode.

### Usage: one row per request, shown per call

**Settings → AI features** shows a family admin what AI cost this month, with each feature's cost on its
row. **Usage history** there (`/settings/ai/usage`) shows what each feature used on each model, this
month or between two dates: calls, tokens, cost and cost per call, with comparison (shadow) runs on
rows of their own. A model without a known price shows "N/A", not zero. If the household added its
own keys, the cost is split between them and the server's. The month is the one the
spending limits count, from the 1st in UTC.

A super admin sees the same table for each household on **Settings → Server AI**, under
**Household limits**, for this month and the server's keys only. It's there once a second household
exists, or a limit is set for the only one. To see why a household reached its limit, look for comparison runs that could
be turned off, and for a costly model on a feature that a cheaper one could do.

Below the totals, the usage page shows one row per AI call. A call that took several requests (a retried
`429` or `503`, for example) opens to show each request with its status, tokens, cost and error,
and the totals count calls. If you query the `llm_usages` table yourself, group by
`COALESCE(call_id, id)` to count calls: older rows, and rows from features that don't use the
transports, have no `call_id` and are calls of one request.

### Costs

Sure records each call's cost as RubyLLM prices it: the provider's reported cost when it sends one
(OpenRouter does), otherwise the call's tokens at the prices in RubyLLM's model registry, including
its long-context, cache and batch tiers. The registry ships with the `ruby_llm` gem, so prices move
with Sure's releases; each AI worker loads the gem's list into the database when it starts on a new
version.

A model whose price RubyLLM doesn't know, or that you pay differently for, can carry its own:
**Prices** on the model's page, or `prices:` in the AI config file, in US dollars per million tokens.

```yaml
models:
  - name: claude-haiku-5-5   # the anthropic preset's own entry, with these prices (prompts up to 100K tokens)
    prices: { input: 0.1, output: 0.5, cache_read: 0.01, cache_write: 0.125 }
```

A rate left out keeps RubyLLM's; cached tokens with no rate of their own cost the input rate.
RubyLLM's prices are the ones its registry lists for the endpoint's provider: its preset's, or the
one its URL belongs to (`https://api.mistral.ai/v1` is Mistral). Any other OpenAI-compatible URL
takes OpenAI's prices for models with OpenAI's names, so set `prices:` there if the gateway charges
differently. The same model can cost differently on two endpoints, and a household's own models cost
what the household sets.

A model with no known price shows N/A, isn't counted in cost totals, and counts as paid for
spending limits. A changed price applies from the next call. Saved costs are not recalculated, and
estimates exclude regional premiums, other service tiers, tool charges and per-page OCR prices.

**Typical usage:** a chat message is 500–2,000 input tokens and 100–500 output tokens (about
$0.002–0.008 on GPT-4.1); categorization is 1,000–3,000 tokens per 25 transactions. To spend less,
put a cheaper model on the background features' routes (or a local one), set spending limits, and
use the usage page or Langfuse to find the costly features.

**Local models** cost the hardware ($500–2,000+ for a GPU, depending on memory) and electricity,
and nothing per request. At around 10,000 messages a month, a cloud model such as GPT-4.1 costs
roughly $200–500 a month, so a GPU pays for itself in 6–12 months. Start with the cloud, and
consider moving the high-volume background features to a local model if costs pass $100–200 a
month.

### Resetting the AI cache

When the background features set a transaction's category or merchant, Sure records that the AI
set it and locks the attribute, so the transaction isn't sent again. To have them looked at again
(after moving a feature to a better model, or to fix systematic mistakes), go to **Settings →
Rules**, open the menu (three dots) and choose **Reset AI cache**. Changing a route's model doesn't
reset it.

Resetting unlocks AI-set attributes and deletes the record of AI changes; your own edits are kept.
Every transaction is then processed again on the next rule run, which **costs money on a cloud
model**: roughly $0.05–0.20 per 100 transactions, depending on the model. Narrow the rule's filters
first.

### Outbound proxy

Sure resolves the proxy once for its AI clients: `HTTPS_PROXY`, then `HTTP_PROXY`, whatever the
scheme of the server it calls, honouring `NO_PROXY` (CIDR blocks such as `10.0.0.0/8` included).
Loopback addresses (`127.0.0.0/8`, `::1`, `localhost`) never go through the proxy. `NO_PROXY`
matches a host exactly as written: `127.0.0.1` doesn't cover `localhost`. This covers every AI
transport, the external assistant and the checks.

## Model recommendations

As of December 2026. For self-hosted chat, see [Improving local model accuracy](#improving-local-model-accuracy)
for model-versus-context tradeoffs and a repeatable comparison checklist.

> 👉 Help us by taking a structured approach to your testing of the models mentioned below. 🙏

**Chat** needs reliable **tool** calling:

- **Cloud:** `gpt-6.2-sol` (reliable function calling), `claude-sonnet-5-5` (excellent reasoning),
  `gemini-3.8-flash` (fast and affordable). For complex analysis, `gpt-6.1-sol`.
- **Local:** `qwen4:35b-a3b` (strong tool calling and reasoning, reads images; about 37 GB at 4-bit),
  `gpt-oss-20b` (12 GB), `qwen3-8b` or `llama3.1:8b` (8 GB, still calls tools).

**Categorization and merchants** need **structured output**, not tools:

- **Cloud:** the chat models, or a cheaper one such as `gpt-6-luna`, `claude-haiku-5-5` or
  `gemini-3.5-flash-lite`; Jev for categorization.
- **Local:** any model that works for chat; smaller ones may suffice. Some models don't follow JSON
  schemas: **Run checks** on **Settings → Server AI** tries it.

## Troubleshooting

Each AI setting shows whether it works, beside the control that changes it. Opening a page calls no
model: it shows what the workers last found.

- **Settings → Server AI** lists each provider's last checks, what's wrong with it and what uses it, and says how many
  things need attention. A provider's own page shows the same.
- **Settings → Documents** has the document store's check, and its embedding provider's beside the
  address and key that fix it.
- **Settings → AI features** says on each row when a household's feature can't run, and why.
- **Settings → Server AI**, under Categories, shows how often a second model agreed, by confidence.

What runs the AI is on **System health → AI** (`/admin/system_health?tab=ai`), for whoever manages the
server. Nothing there can be changed:

- **AI workers**: each AI worker, what waits in each AI queue, and each of your own model servers' place
  count with **Answer chat first** on.
- **Last 7 days**: per model and feature, the share of answers that couldn't be used, and of calls it
  took over from another model. Calls on a household's own key aren't counted.
- **Configuration and tracing**: what sets the AI configuration, and where traces go.
- **Details for a bug report**: text to paste. It holds no keys, web addresses, household names, prompts
  or transactions, and your own server names are replaced (`local-1`).

Saving a provider or one of its models checks the ones in use. **Run checks** on Server AI checks them
all, and **Check** on Documents only the store.

**Run checks** queues one job per model on the `ai_background` queue, so the checks need a worker
running the AI capsules. Each check uses the model's own provider, key, headers and **timeout**, as
real calls do: raise the provider's timeout if a slow model times out. First comes whether the model
is up, as the provider's check is set (**List models** or **Send a tiny chat**); then each capability
it declares:

| Capability | What is sent |
| --- | --- |
| Tools | A request to call one made-up tool |
| Structured output, Vision, Documents, OCR | A made-up one-page statement, as text, an image or a PDF |
| Embedding | One short text |
| Judge | One made-up transaction |

Your data is never sent, but a paid provider charges for these requests. An external assistant is only
asked for its list of models, never sent a chat. Streaming, thinking and calibrated confidence
aren't checked. A model checked less than a minute ago isn't checked again. Results are kept for 24
hours in Sidekiq's Redis, with their age. They appear on an open page as they arrive when Action Cable
uses Redis; in development, reload it yourself.

A model that can't be reached is also skipped by real calls for a minute, so its features move to the
next model on their route. Failed checks are written to **Settings → Debug logs** and to the log, with
addresses redacted and without credentials.

With the `llama_cpp` and `ollama` presets, a check also reads the context window the server runs the
model with, and warns when the model is set to a larger one. Ollama reports a loaded model's own
window, else the most the model can take.

**A feature stops working.** Each row of **Settings → AI features** says when its feature can't
run, and why. Family admins also see a banner on every page when a feature that worked has stopped:
every model it could use is down, a spending limit is reached, or it now sends more than the
household agreed to. Dismissing the banner hides those problems until the next sign-in.

**Workers with different configurations.** Each AI worker publishes which AI configuration it
loaded when it started. System health warns, and names the workers, when they loaded different ones:
give them all the same `AI_CONFIG` file and restart them. It also warns when more than one AI worker
runs with **Answer chat first** on and a local model host, because each worker counts that host's
requests on its own. Changes made on the pages reach every process without a restart.

### Chat fails with a bare "404" (a model without tools)

**Symptom:** The assistant answers every message with an unexplained `404` (or another opaque
provider error), while the same model works for categorization.

**Cause:** The assistant reads accounts, transactions and holdings through tool calls, so every chat
request carries a `tools` payload. A model without function calling rejects it; OpenRouter answers
`404` for models such as `tngtech/deepseek-r1t2-chimera:free`.

**Confirm it:** choose **Run checks** on **Settings → Server AI**. The provider's row says *The server refuses
tools for this model* when the server answered a plain chat but rejected the same request carrying
tools, and *The model answered without calling the tool* when it answered with text instead.

**Fix:** Put a model your provider documents as supporting tools first on the Chat route (see
[Model recommendations](#model-recommendations)), and take **Tools** off the model that can't. Free
tiers are a poor place to look: providers commonly log their prompts and completions for training,
and the assistant sends your accounts, transactions and holdings in every tool call.

### "Fixed prompt tokens exceed context budget"

**Symptom:** Categorization or merchant detection fails at once with an error like
`Fixed prompt tokens (2108) exceed context budget (1280)`.

**Cause:** The usable prompt is the model's context window minus its answer limit, and Sure's
instructions, the household's categories and the schema didn't fit before any transaction was added.

**Fix:** Raise the model's **context window** to what the server actually runs (for example 8192 or
more), or set a larger one on that feature's route entry. Make sure the server's own window is at
least as large (Ollama: `OLLAMA_CONTEXT_LENGTH`).

### Chat errors while the model is still generating

**Symptom:** The chat shows "Thinking…" for a while, then an error saying the assistant is not
available — but the model does produce a reply, and Usage history shows tokens were generated.

**Cause and fix:** The chat turn timeout is shorter than the turn. Size it as a sum of the
endpoint's timeout over every round, as in [Timeouts and tool rounds](#timeouts-and-tool-rounds),
or lower the tool rounds. If it ends up below what the turn takes, the job keeps running and
spending tokens after the chat has given up.

### Slow responses

- **Cloud:** try a faster model, and check the provider's status page.
- **Local:** check that the GPU, not the CPU, is doing the work (near 100% during a reply), try a
  smaller model, and look for thermal throttling. If requests time out, raise the endpoint's timeout.

### A model isn't found

On a cloud provider, check the model's name as the provider spells it. On a local server, make sure
the model is pulled (`ollama list`, then `ollama pull model-name`) and named exactly as the server
lists it; the provider's check says whether the server lists it.

### "Failed to generate response" with the external assistant

Check in order:

1. **Is external routing active?** The household has **Let &lt;agent&gt; answer chats** on, on **Settings → AI
   features**, under Chat. The switch appears once the server has an agent.
2. **Can Sure reach the agent?** Test from inside the worker (use `sh -c` so the variable expands
   there; set `AGENT_URL` and `AGENT_TOKEN` to the endpoint's URL plus `/chat/completions` and its key):
   ```bash
   kubectl exec deploy/sure-worker -c sidekiq -- \
     sh -c 'curl -s -o /dev/null -w "%{http_code}" \
     -H "Authorization: Bearer $AGENT_TOKEN" \
     -H "Content-Type: application/json" \
     -d "{\"model\":\"test\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}" \
     $AGENT_URL'
   ```
   - **Exit code 7 (connection refused):** a network policy is blocking. Check egress rules, and
     remember to use the `targetPort`, not the service port.
   - **HTTP 401/403:** the endpoint's key doesn't match the agent's token.
   - **HTTP 404:** wrong URL path.
3. **Check worker logs** for the actual error:
   ```bash
   kubectl logs deploy/sure-worker -c sidekiq --tail=50 | grep -i "external\|assistant\|error"
   ```
4. **If using Pipelock:** check its logs. A crashed Pipelock proxy can block outbound requests:
   ```bash
   kubectl logs deploy/sure-pipelock --tail=20
   ```

### pgvector and embeddings

**Settings → Documents** shows the PostgreSQL check under **For this server**, and the embedding model's under **Provider**.

If PostgreSQL reports that the `vector` extension is not enabled, make sure the database image
includes pgvector, then enable the extension as a database owner or superuser:

```bash
sudo -u postgres psql -d sure_production -c "CREATE EXTENSION IF NOT EXISTS vector;"
```

If embedding calls fail because the vectors have another size than the model is set to, set the
model's **embedding dimensions** to the provider's documented size (for example,
`gemini-embedding-2-preview` returns 3072 by default). If the embedding check times out, raise the
embedding endpoint's timeout, which its check and real calls share.

### High costs

Check the usage page (or Langfuse) for the feature and model behind the spend, unusually long
conversations, and comparison runs you could turn off. Move background features to a cheaper or
local model, and set a monthly spending limit on the endpoint.

## Testing and evaluation

### Manual testing

1. Go to the chat in Sure, and try:
   - "Show me my total spending this month"
   - "What are my top 5 spending categories?"
   - "How much do I have in savings?"
2. Check that responses are relevant, that tool calls run (you'll see "Analyzing your data..."
   briefly), and that the numbers match your own data.

### Benchmarking models

1. **Speed:** send the same prompt to different models, and measure the time to the first token and
   to the whole reply.
2. **Quality:** write 10–20 realistic financial questions, get each model's answers and rate their
   accuracy and helpfulness by hand. Good questions exercise different skills: simple retrieval
   ("What's my checking account balance?"), aggregation ("Total spending on restaurants last
   month?"), comparison ("Am I spending more or less than last year?"), analysis ("What are my
   biggest expenses this quarter?") and forecasting ("When will I reach $10k savings?").
3. **Cost:** work out the cost per interaction from the usage page, at your expected volume.

Langfuse datasets can hold the questions and compare models and prompts against them. Sure's own
evals score categorization and chat on a fixed dataset; see the
[AI pipeline guide](../llm-guides/ai-pipeline.md).

## Assistant architecture

This section is for contributors. Chat runs on RubyLLM's persisted chat (`acts_as_chat`, `acts_as_message`); Sure decides what each turn runs on and when it stops.

### One turn

1. `Chat#ask_assistant_later` saves the person's message, or queues it while a reply runs, and enqueues `ChatResponseJob`.
2. The job runs `Ai::Conversation#respond` on the chat lane. It asks the router for the chat route (`Ai.plan(:chat, ...)`), then runs one turn through the route's transport (`converse`), failing over to the next route only before the first chunk.
3. RubyLLM runs the turn: the claim on the chat, the tool calls, a Stop (`Chat#stop!`), and resuming an unfinished round after a worker dies (`ChatResumeJob`).
4. A failure, a Stop or the deadline leaves `chats.reply_error`, which the chat shows with Retry.

The family's switch for agents (`families.assistant_type`) picks who answers:

- **builtin:** the chat route's models, with Sure's system prompt and its functions as tools (`Ai::Conversation::SureTool`).
- **external:** the chat route's agent endpoint. It runs its own prompt and tools and reaches Sure through `/mcp`, so the turn sends neither. Each chat is its own session on the agent.
- **Chat row off:** no in-app chat (`Ai::Consent` denies it with `no_family_consent`); MCP is unaffected.

Every chat entry point declares `requires_ai :chat`, so the pages, the API and the router give the same answer.

### Function registry

`Assistant.function_classes(user = nil)` centralizes all available financial
tools. The full list lives in `app/models/assistant.rb` (not repeated here;
it drifts). Passing a user matters: preview tools
(`PREVIEW_FUNCTION_CLASSES`) are appended only when that user has preview
features enabled. They're defined in `app/models/assistant/function/`, used by
the builtin assistant as tools, and exposed through the MCP endpoint; the tool
tables are in [mcp.md](mcp.md#available-tools).

### Tool rounds

- The cap counts **rounds** (model round-trips), not individual calls;
  parallel calls in one round count once. Default 8, set as **Rounds of
  lookups**. After the last round the model answers once more without tools,
  so the chat gets an answer.
- Tool failures do not raise out of the turn. `Assistant::FunctionToolCaller`
  returns `{error:, hint:}` results, and the system prompt tells the model to
  follow the hint and retry exactly once. Functions should return
  `{ error: "...", message: "..." }`-shaped soft failures for expected
  problems (unknown ids, invalid dates) rather than raising.

### System prompt structure

The prompt is `app/prompts/chat_system/instructions.txt.erb` (byte-stable,
which providers can cache as a repeated prefix) followed by a volatile
`## Session context` block from `context.txt.erb` in the same folder: date, formats, currency,
an account roster and category names. The roster collapses to counts beyond
25 accounts, categories beyond 60 names, and both collapse whenever the
model's context window is below 4096 tokens.

### Custom system prompts

The builtin assistant's system prompt lives in `app/prompts/chat_system/`. It doesn't apply to
external assistants, which manage their own prompts. The prompt has two halves:
`instructions.txt.erb`, which is byte-identical on every request (providers cache and discount an
exactly-repeated prefix), and `context.txt.erb`, a trailing `## Session context` block holding
everything volatile (date, currency, account roster, categories). A family override replaces the
instructions and keeps the session context.

#### In the browser (per family, no redeploy)

On **Settings → AI features**, Chat, Categories and Merchants each have a **Prompt** line that says which
version runs. **Edit** opens it. The choice is the family's own, and never affects another family on
the same server.

| Version | What it is |
| --- | --- |
| **Automatic** (default) | For Claude on Anthropic, Standard on OpenAI's own service, Simple on any other compatible server |
| **Standard** | The detailed one |
| **Simple** | Adds an example of the answer, for small models and servers that ignore strict formatting |
| **For Claude** | Written for Anthropic's models |
| **Our own** | The family's words, up to 20,000 characters, starting from the version in use |

Chat has only Automatic and Our own. Its page also has the "Dig in with AI" question sent from an
insight. The Merchants version also covers finding websites and logos, though its own words don't.
Bills and PDF import can't be changed.

Choosing another version keeps the family's own words but stops using them. A version chosen here
beats the `prompt` a config file names. Upgrading from two per-provider overrides keeps the one for the
provider in use; if the two differed, the page shows the other until you next save it.

The built-in prompts live in `app/prompts/`, one folder per version. A route entry in the AI config file can
name the folder its model gets.

Overriding the chat prompt gives up some prompt caching. The static half is
byte-stable so providers discount the repeated prefix; a family that overrides it
gets its own prefix, which no longer shares a cache entry with other families on
the same API key. The first request after each edit also pays full price. The
result is a small, temporary increase in cost.

Evals always score the default. `Eval::Runners::ChatRunner` renders
`chat_system/instructions` directly, which keeps eval scores reproducible. Editing a
family's prompt does not change them.

OpenAI-compatible servers need a little more care. The categorizer and
merchant parsers look for a `{"categorizations": [...]}` or `{"merchants": [...]}`
wrapper key, but Sure also asks for that key in a per-request message your
override does not replace, so rewording or dropping the example JSON is safe on
its own. Parsing breaks when an override *contradicts* the output format:
asking for reasoning before the answer, a different wrapper key, YAML, or tags
around the result. Smaller local models tend to follow the system prompt over
the per-request one, so the page warns when such an override drops the example
JSON.

That risk applies to every **JSON mode** except a strict schema the endpoint
honors: `none` applies no constraint, `json_object` guarantees JSON but not the
shape, and `auto` (the default) tries `strict`, then `json_object`, then `none`,
moving on when the answer doesn't parse or more than half the results come back
empty. Native OpenAI (strict schema) and Anthropic (native structured output)
enforce the shape server-side. In `auto`, bill setup and PDF import ask an
OpenAI-compatible server for `json_object`, then no format if it answers 400;
set the endpoint's JSON mode to `strict` to give them the strict schema too. Any
other JSON mode applies to every feature.

#### In code (the default every family starts from)

1. Fork the repository
2. Edit `app/prompts/chat_system/instructions.txt.erb` (keep customizations
   there so the prompt stays cacheable; only put genuinely per-request data in
   `context.txt.erb`)
3. Rebuild and deploy

### Rate limiting

To prevent abuse or runaway costs, use [Rack::Attack](https://github.com/rack/rack-attack) (already
included) in `config/initializers/rack_attack.rb`:

```ruby
# Limit chat creation to 10 per minute per user
throttle('chats/create', limit: 10, period: 1.minute) do |req|
  req.session[:user_id] if req.path == '/chats' && req.post?
end
```

## Deprecated environment variables

Before the settings pages, AI was set up with environment variables. They still work, and are
**removed in a later release**. An AI worker without `AI_CONFIG` that finds one of the variables
that name an endpoint or its key (`OPENAI_ACCESS_TOKEN`, `OPENAI_URI_BASE`, `ANTHROPIC_API_KEY`,
`ANTHROPIC_ACCESS_TOKEN`, `ANTHROPIC_BASE_URL`, `JEV_API_KEY`, `JEV_ENDPOINT`, `EMBEDDING_URI_BASE`
or `EXTERNAL_ASSISTANT_URL`) loads them into the database at startup, and Server AI is
read-only with a notice naming them. A tuning variable alone, such as `AI_RESPONSE_TIMEOUT`, doesn't
make the environment the source. Under the pages or the AI config file, an AI worker that finds an
old variable names it in its own log as ignored.

**To move off them:** start the new release once with your variables, so the worker saves what
they set up, then remove them and restart the AI workers; the pages take over the same endpoints,
models and routes. Or write a file with `bin/rails ai:export_config` and set `AI_CONFIG`. The
[upgrade notes](../releases/upgrades/next.md) give the order for Docker Compose.

| Variable | What it set | Now |
| --- | --- | --- |
| `OPENAI_ACCESS_TOKEN` | The OpenAI key, or any OpenAI-compatible server's | The **Key** of an endpoint named `openai` (or `openai_compatible` with a custom URL) |
| `OPENAI_URI_BASE` | A custom OpenAI-compatible server | That endpoint's **Address** |
| `OPENAI_MODEL` | The model every feature used | A model on that endpoint, in the routes |
| `OPENAI_REQUEST_TIMEOUT` | Each request's timeout | The endpoint's **Timeout (seconds)** |
| `OPENAI_EXTRA_HEADERS` | Extra headers, a JSON object; a `{session_id}` value became the chat's id | The endpoint's **Extra headers (JSON)**, with `{session_id}` as before ([Extra headers](#extra-headers)) |
| `OPENAI_SUPPORTS_STREAMING` | Whether chat streamed | The endpoint's **Show replies as they're written** |
| `OPENAI_SUPPORTS_RESPONSES_ENDPOINT` | OpenAI's Responses API | The endpoint's **Responses API** |
| `OPENAI_SUPPORTS_PDF_PROCESSING` | PDF import on a custom server | The model's **Vision** and **Documents** |
| `LLM_PROVIDER` | OpenAI-compatible or Anthropic first | The order of each route |
| `LLM_JSON_MODE` | How structured output was asked for | The endpoint's **JSON mode** (a route entry can override it) |
| `LLM_CONTEXT_WINDOW` | The token budget | The model's **Context window** |
| `LLM_MAX_RESPONSE_TOKENS` | The reply limit | The model's **Answer limit** |
| `LLM_MAX_ITEMS_PER_CALL` | Transactions per background call | The model's **Items per call** |
| `ANTHROPIC_API_KEY`, `ANTHROPIC_ACCESS_TOKEN` | The Anthropic key | The **Key** of an endpoint named `anthropic` |
| `ANTHROPIC_BASE_URL` | An Anthropic-compatible gateway | That endpoint's **Address** |
| `ANTHROPIC_MODEL` | The Anthropic model | A model on that endpoint, in the routes |
| `ANTHROPIC_MAX_TOKENS` | The reply limit | The model's **Answer limit** |
| `ANTHROPIC_REQUEST_TIMEOUT` | Each request's timeout | The endpoint's **Timeout (seconds)** |
| `JEV_API_KEY`, `JEV_ENDPOINT`, `JEV_MODEL` | Jev for categorization | An endpoint from a Jev preset, its model first in the Categories route |
| `JEV_CONCURRENCY` | Parallel Jev requests | The endpoint's **Requests at once** |
| `JEV_REQUEST_TIMEOUT` | Each Jev request's timeout | The endpoint's **Timeout (seconds)** |
| `CATEGORIZATION_PROVIDER` | Jev or the LLM for categorization | The order of the Categories route |
| `EMBEDDING_URI_BASE`, `EMBEDDING_ACCESS_TOKEN` | The embedding server | An endpoint named `embed`, with **Use the address as written** |
| `EMBEDDING_MODEL`, `EMBEDDING_DIMENSIONS` | The embedding model and its size | The model and its **Embedding dimensions**, chosen on **Documents** |
| `VECTOR_STORE_PROVIDER` | Where documents are indexed | **Store** on **Documents** (`vector_store_backend` in the file) |
| `EXTERNAL_ASSISTANT_URL`, `EXTERNAL_ASSISTANT_TOKEN` | The external assistant | An agent named `external_assistant` |
| `EXTERNAL_ASSISTANT_AGENT_ID`, `EXTERNAL_ASSISTANT_MODEL` | Which agent | Its **Which agent** and model |
| `EXTERNAL_ASSISTANT_ALLOWED_EMAILS` | Who may use it | Its **Who can use it** |
| `ASSISTANT_MAX_TOOL_CALL_ITERATIONS` | Tool rounds per chat turn | **Rounds of lookups** on **Server AI**, under **Chat replies** (`ai_max_tool_rounds`) |
| `AI_RESPONSE_TIMEOUT` | The chat turn timeout | **Time limit** in the same place (`ai_response_timeout`) |
| `AI_LOCAL_CHAT_FIRST` | Answer chat first | **Answer chat first** in the same place (`ai_local_chat_first`) |

The endpoint names in the table are the ones the variables created, so a file or page that keeps
them keeps the household keys, models and route entries on them. Variables that nothing reads any
more, whatever configures AI (`ASSISTANT_TYPE`, `CATEGORIZATION_CONFIDENCE_THRESHOLD`,
`CATEGORIZATION_SHADOW_RATE` and others), are listed in the
[upgrade notes](../releases/upgrades/next.md#variables-no-longer-read).

## Resources

- [OpenAI documentation](https://platform.openai.com/docs)
- [Anthropic documentation](https://docs.anthropic.com/)
- [Ollama documentation](https://github.com/ollama/ollama)
- [OpenRouter documentation](https://openrouter.ai/docs)
- [Langfuse documentation](https://langfuse.com/docs)
- [Sure's GitHub repository](https://github.com/we-promise/sure)

For issues with AI features, check this guide and **Settings → Server AI** first, then search
[existing GitHub issues](https://github.com/we-promise/sure/issues). A new issue should include the
text from **System health → AI** (it holds no keys), the error messages, the steps to reproduce, and
what you expected.
