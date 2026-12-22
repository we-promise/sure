# LLM Configuration Guide

This document explains how Sure uses Large Language Models (LLMs) for AI features and how to configure them for your deployment.

## Overview

Sure includes an AI assistant that can help users understand their financial data by answering questions about accounts, transactions, income, expenses, net worth, and more. The assistant uses LLMs to process natural language queries and provide insights based on the user's financial data.

> [!CAUTION]
> Only `gpt-4.1` was ever supported prior to `v0.6.5-alpha*` builds!

> 👉 Help us by taking a structured approach to your issue reporting. 🙏

## Architecture: Two AI Pipelines

Sure has **two separate AI systems** that operate independently. Understanding this is important because they have different configuration requirements.

### 1. Chat Assistant (conversational)

The interactive chat where users ask questions about their finances. A family admin turns it on or off with the Chat switch on **Settings → AI features**. One of two backends answers:

- **Builtin** (default): Uses the LLM provider selected by `LLM_PROVIDER`: the OpenAI-compatible provider (`OPENAI_ACCESS_TOKEN` / `OPENAI_URI_BASE` / `OPENAI_MODEL`, the default) or the [native Anthropic provider](#anthropic-native). Calls Sure's function tools directly (get_accounts, get_transactions, etc.).
- **External**: Delegates the entire conversation to a remote AI agent. The agent calls back to Sure via MCP to access financial data. A family admin chooses it with **Let &lt;agent&gt; answer chats**, under Chat, once the server lists an agent.
- **Chat off**: Turning the Chat row off removes the in-app chat for the household: the right-hand chat sidebar and its toggle, the mobile Assistant tab, and the buttons that start a chat. Bring your own agent and connect it through [MCP](mcp.md), which keeps working. This replaces the old `mcp_only` assistant type: the upgrade turns such a household's Chat row off.

### 2. Auto-Categorization and Merchant Detection (background)

Background jobs that classify transactions and detect merchants. These use the LLM provider selected by `LLM_PROVIDER` (OpenAI-compatible or native Anthropic; categorization uses [Jev](#jev-typesafe-for-categorization) instead when the instance chooses it), regardless of what the chat assistant uses. They rely on structured output with JSON schemas, not conversational chat.

### What this means in practice

| Chat | Chat assistant | Auto-categorization |
|---------|---------------|---------------------|
| Built-in (default) | Uses the LLM provider | Uses the LLM provider |
| External | Uses external agent | Still uses the LLM provider |
| Off | None in app; connect your own agent via MCP | Unchanged; follows its own row |

If you use an external agent for chat, you still need an LLM provider configured (`OPENAI_ACCESS_TOKEN` or `ANTHROPIC_API_KEY`) for auto-categorization and merchant detection to work. The two systems are fully independent.

With Chat off, the buttons that start a chat go too, including the bills AI review. Smart fill and smart configuration don't start a chat, so they follow the Bills row and each member's own AI switch. Insights never use AI: their text comes from templates.

### Turning AI features on (consent)

Each household decides which AI features send its data. A family admin has a switch for Chat, Categories, Merchants, Bills and PDF import on **Settings → AI features**, and one for document search on **Settings → Documents**. While a feature is off, its row says what turning it on would send, and to which providers, including those used only when the first is down. A switch applies at once.

- **A new household starts with every feature off.** At onboarding, an admin who is the household's only member and chooses AI also turns every feature on; the step says so and lists what each sends. In a household with other members, each person's answer covers only their own account, and the admin turns features on in Settings. Nothing at onboarding turns a feature off.
- **Categories and Merchants run from a rule.** Turning one on adds a rule for new transactions, after the household's other rules, unless one already has that action. If the rule is off or deleted, the row says so and offers to start it. Turning the feature off leaves the rule alone.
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
- **Tracing:** with Langfuse keys set (content mode), the page names the Langfuse host, since prompts and answers go there too.

### Where AI jobs run (Sidekiq lanes)

AI work runs in the Sidekiq `worker`, in capsules of its own, so a slow model can't hold up syncs, balance recalculation and scheduled jobs. Each AI feature has a lane, and each lane a queue. The capsules are defined in `config/sidekiq.yml`:

| Capsule | Queues | Threads | Jobs |
|------|--------|---------|------|
| default | `scheduled`, `high_priority`, `medium_priority`, `low_priority`, `default` | `RAILS_MAX_THREADS - RAILS_AI_MAX_THREADS` (3 - 1 = 2) | syncs, balances, rules, imports, scheduled jobs |
| ai_chat | `ai_interactive` | `RAILS_AI_MAX_THREADS` (default `1`) | chat |
| ai | `ai_prompt` and `ai_background`, in turns (prompt first if you turn that on) | `RAILS_AI_MAX_THREADS` (default `1`) | PDF processing and document indexing (`ai_prompt`); auto-categorization, merchant detection and enhancement (`ai_background`) |

- `RAILS_MAX_THREADS` sizes the worker's database pool, as before, and is split between the default and `ai` capsules. It must be greater than `RAILS_AI_MAX_THREADS` (so at least `2` by default): a capsule with 0 threads stops the worker from starting ("Concurrency of 0 is not supported"). The `ai_chat` threads come on top; each holds a database connection only for each query, so the pool doesn't usually need to grow. Puma reads the same variable, so if you lower it for the web service to save memory, set the worker's separately.
- **`RAILS_AI_MAX_THREADS=0`** (or a negative value) leaves both AI capsules out of that worker. With several workers sharing one local model host, set it on all but one, so one worker sends that host its AI work.
- **Chat has its own threads,** as many as `RAILS_AI_MAX_THREADS`, so it never waits for a background job's thread. With **Local model, one household** turned on, it goes first at a local model too (next point).
- **With Local model, one household turned on, a local model host takes requests in lane order.** Each worker asks a llama.cpp server how many slots it has (`/props`) and sends it at most that many AI requests at once, or the endpoint's parallel requests (one by default) for another server. A PDF import or document waits for a slot; a background job that finds none free runs again a few seconds later, and a chat or another interactive request interrupts background work, which is sent again afterwards; a request interrupted twice then runs to its end. The interrupted request's work is lost, and llama.cpp stops reading a long prompt only between batches, so a chat can wait for one batch. With two or more slots, one is kept for interactive requests. Local requests give up connecting after 10 seconds, so a host that's off doesn't hold a slot. Through an HTTP proxy, an interrupt frees the server only if the proxy also closes its connection to it, and a dead host answers only after the proxy's own timeout, so put local model hosts in `NO_PROXY`. Each worker process keeps its own count, so use one worker process with this setting. With the setting off (the default), Sure sends local requests as they come and the server queues them itself.
- **Prompt and background work take turns.** The `ai` capsule picks between `ai_prompt` and `ai_background` at random on each fetch, as PDF import and categorization shared one queue before, so a long PDF backlog can't stop categorization. For a household running a local model on its own hardware, **Local chat first** under **Settings → AI routes → Options** (or `ai_local_chat_first: true` in the AI config file) runs waiting PDF imports and document indexing before background work instead; background work then waits while any prompt work is queued. It also makes **Stop** in chat close the request to the model at once, which frees the model server; without it, a Stop shows at once but the request ends when the model sends its next piece of text. Neither interrupts the AI job already running. Auto-categorization, merchant-detection and merchant-enhancement jobs run one batch each, of at most `LLM_MAX_ITEMS_PER_CALL` items (default `25`), fewer if the batch doesn't fit the context window, and enqueue the rest at the back of the queue, so a large run takes turns with other families' work; PDF import and chat jobs can make several calls. With one AI thread, a PDF import waits behind the AI job already running.
- **Visible waiting:** a chat that waits for another interactive request at its local model host says "Waiting in line ..." in its bubble. A chat still in the queue, or waiting for its model host, isn't given up on. `AI_RESPONSE_TIMEOUT` counts from when its job starts.
- **Chat reservation:** with **Local model, one household** turned on, while you click into or type in the chat box, and chat's model is local, that host starts no new PDF or background AI request for 60 seconds, so your message reaches the model next. PDF requests wait, and background jobs come back later; a request that is already running isn't interrupted until you send the message, which also ends the hold. Back-to-back holds stop after 15 minutes and resume 60 seconds later, so background AI work gets a turn. While work is put off, a bubble above the chat box shows the countdown, or says one is still finishing. A cloud model holds nothing. With an external assistant, whose own models may be on any of your local model hosts, typing and the assistant's whole answer hold new background requests off all of them; PDF requests still start, and a request or a local Jev batch already running finishes first. With the setting off, nothing is held.
- **One AI thread suits a model that serves one request at a time,** such as a local model on CPU: background calls then run back to back, keeping the model's prompt cache warm. If your provider serves requests in parallel (hosted APIs, or a local server with several slots), raise `RAILS_AI_MAX_THREADS`, and `RAILS_MAX_THREADS` by the same amount so the default capsule keeps its threads. It also sets how many chats the worker answers at once, external assistant chats included. An agent that answers one chat at a time, such as OpenClaw on one local model, gains nothing from more: the next chat only waits in the agent instead of in the queue, with its time already running.
- **The worker must load `config/sidekiq.yml`,** as `bundle exec sidekiq` does by default. A worker started with its own queue list (`sidekiq -q …`, a custom Helm `worker.command`) doesn't get the AI capsules. If no worker polls `ai_interactive`, `ai_prompt` and `ai_background`, **System health** (`/admin/system_health`) and the site-wide banner report "No worker is processing the AI queues", and the chat page warns that responses may not be delivered. Keep `-C config/sidekiq.yml`; adding `-q ai_interactive -q ai_prompt -q ai_background` also works, but AI jobs then share that worker's threads, and chat has no threads of its own.
- **System health:** AI backlog doesn't count towards "queue backed up" (a large merchant-detection run can queue for hours), but "Oldest job age" still includes it. Check the queue table or `/sidekiq` to see which queue is waiting.
- **Upgrading:** AI jobs moved from `ai_high_priority` and `ai_low_priority` to the three lane queues, and chat got the `ai_chat` capsule. The `ai` capsule still drains the old two queues for one release, so jobs already queued there run once (`ai_low_priority`'s in the prompt lane, so they wait for a local model host rather than being put back); while they hold jobs, System health also reports a worker that doesn't poll them. A custom `sidekiq.yml` needs the new queues and the `ai_chat` capsule (copy the shipped one): a worker started with the old file leaves chats unanswered, and System health reports "No worker is processing the AI queues". Each worker running the AI capsules has `RAILS_AI_MAX_THREADS` more threads, for chat.
- **Upgrading from before the AI queues:** AI jobs moved from `high_priority` (chat), `medium_priority` and `scheduled` to the AI queues. Chat jobs already queued under the old queue names still run once, in the default capsule; the background AI jobs changed class too, and their old classes still run them for one release (see below).
- **Large batches:** Sure doesn't limit `LLM_MAX_ITEMS_PER_CALL`. A batch is cut to fit the context window (`LLM_CONTEXT_WINDOW` minus the reply limit and the prompt itself), and a batch that still overflows, or whose answer stops at the reply limit, is halved and sent again. On OpenAI's own API and on Anthropic the window counts only when `LLM_CONTEXT_WINDOW` is set, so their batches are capped by `LLM_MAX_ITEMS_PER_CALL` alone; raise `ANTHROPIC_MAX_TOKENS` (default `4096`) with the batch size so fewer answers get cut.
- **Upgrading:** every background AI feature now runs as `Ai::GenerationJob`. The old job classes (`AutoCategorizeJob`, `AutoDetectMerchantsJob`, `EnhanceProviderMerchantsJob`, and `WorkerAiHealthCheckJob` for the worker check) stay for one release, so a job already queued under one, in whichever queue and including its retries, still runs and hands its work to the new job, and a rule run waiting on it still finishes. They're removed in the next release, so upgrade through this one rather than skipping it.

## The AI config file

Sure keeps its AI configuration in the database: endpoints (where requests go, with
their keys), the models each one serves, and each feature's route (which models it
uses, in order). The web and every worker read the same rows. Three things can fill
them, and one owns them at a time:

| Source | Set by | Changed by |
| --- | --- | --- |
| **AI config file** | `AI_CONFIG` on the workers that run the `ai` and `ai_chat` capsules | editing the file and restarting those workers; the AI settings in the UI are refused |
| **Settings UI** (default) | **Settings → Server AI** and **Settings → Documents** | saving a page; every process reads the change on its next AI call |
| **Environment variables** (deprecated) | `OPENAI_*`, `ANTHROPIC_*`, `LLM_*`, `JEV_*`, `EMBEDDING_*` and the others below, on the AI workers | restarting the AI workers; the UI shows a deprecation notice |

The file is YAML. A `preset` fills in a provider's usual fields and models, so most
endpoints need only a name, a preset and a key; keys come from the environment as
`${VAR}`. See [`config/ai.example.yml`](../../config/ai.example.yml):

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
    api_key: ${ANTHROPIC_API_KEY}

routes:
  chat:       [anthropic/claude-sonnet-4-6]
  categorize: [gpu/qwen3-8b, anthropic/claude-haiku-4-5]

settings:
  vector_store_backend: pgvector   # with qdrant, QDRANT_URL and QDRANT_API_KEY stay environment variables
  ai_local_chat_first: false       # "Answer chat first" on Settings → Server AI
```

Presets live in [`config/ai/presets`](../../config/ai/presets): `openai`, `anthropic`,
`openrouter`, `gemini`, `ollama`, `llama_cpp`, `lm_studio`, `mistral`, `cohere`, `jev`,
`jev_local` and `jev_openrouter`. A worker whose file doesn't load (a YAML error, an
unknown key, a route naming a model no endpoint lists, a `${VAR}` that isn't set)
stops at startup with the line at fault, and the configuration already in the database
stays.

**Moving off environment variables.** On an AI worker, run

```sh
bin/rails ai:export_config > ai.yml
```

It prints the configuration the database holds now as a config file, with each secret
replaced by a placeholder that a comment at the top lists: `${AI_KEY_<ENDPOINT>}` for a key,
`${AI_HEADER_<ENDPOINT>_<HEADER>}` for an extra header's value, and `${AI_URL_<ENDPOINT>}`
for a base URL holding a password. Keys saved only in the UI aren't anywhere else, so to get
their values too, run

```sh
bin/rails ai:export_config -- --with-secrets > ai.yml
```

which also writes each variable and its value to `.env.ai_config_secrets` (readable only by
its owner, and ignored by git and Docker builds). Move them into your secret store and then
delete it, or keep it as the workers' `env_file:`: in that case it is where the keys live, so
keep it, and back it up as you would a secret store. Mount `ai.yml`, point `AI_CONFIG` at it
and remove the old variables.
The environment variables in the rest of this guide keep working until they're removed
in a later release.

Under the Settings UI, the AI workers no longer read AI environment variables at startup: the
rows are the configuration, and an AI worker that finds an old AI variable names it in the log
and in **Settings → Debug logs** as ignored. An install that has only environment variables and
no `AI_CONFIG` keeps running on them (the deprecated source above), with the pages read-only and a
notice naming the variables; set `AI_CONFIG`, or remove the variables, to move off them. A
tuning variable alone, such as `AI_LOCAL_CHAT_FIRST`, doesn't make the environment the source.

**Upgrading: variables no longer read.** These are ignored whatever configures AI, and an
AI worker names any it finds at startup:

| Variable | Instead |
| --- | --- |
| `ASSISTANT_TYPE` | Each family's Chat switches, in **Settings → AI features** (`mcp_only` became Chat off) |
| `CATEGORIZATION_CONFIDENCE_THRESHOLD` | Each family's value in **Settings → AI features**, under Categories (a preview feature) |
| `CATEGORIZATION_SHADOW_RATE` | The share of runs compared, on **Settings → Server AI**, under Categories (`settings: ai_shadow_rates:` in the AI config file) |
| `AI_HEALTH_PROBE_TIMEOUT` | None: a check uses its endpoint's own timeout |
| `AI_HEALTH_PROBE_CACHE_TTL` | None: results are kept for 24 hours, with their age |
| `LLM_MAX_HISTORY_TOKENS`, `LLM_SYSTEM_PROMPT_RESERVE` | The model's `context_window` and `max_output_tokens` |

## Quickstart: OpenAI Token

The easiest way to get started with AI features in Sure is to use OpenAI:

1. Get an API key from [OpenAI](https://platform.openai.com/api-keys)
2. Set the environment variable:
   ```bash
   OPENAI_ACCESS_TOKEN=sk-proj-...your-key-here...
   ```
3. (Re-)Start Sure (both `web` and `worker` services!) and the AI assistant will be available to use after you agree/allow via UI option

That's it! Sure will use OpenAI's with a default model (currently `gpt-4.1`) for all AI operations.

## Local vs. Cloud Inference

### Cloud Inference (Recommended for Most Users)

**What it means:** The LLM runs on remote servers (like OpenAI's infrastructure), and your app sends requests over the internet.

| Pros                             | Cons |
|------                            |------|
| Zero setup - works immediately   | Requires internet connection |
| Always uses the latest models    | Data leaves your infrastructure (though transmitted securely) |
| No hardware requirements         | Per-request costs |
| Scales automatically             | Dependent on provider availability |
| Regular updates and improvements | |

**When to use:**
- You're new to LLMs
- You want the best performance without setup
- You don't have powerful hardware (GPU with large VRAM)
- You're okay with cloud-based processing
- You're running a managed instance

### Local Inference (Self-Hosted)

**What it means:** The LLM runs on your own hardware using tools like Ollama, LM Studio, or LocalAI.

| Pros                                                | Cons |
|------                                               |------|
| Complete data privacy - nothing leaves your network | Requires significant hardware (see below) |
| No per-request costs after initial setup            | Setup and maintenance overhead |
| Works offline                                       | Models may be less capable than latest cloud offerings |
| Full control over models and updates                | You manage updates and improvements |
| Can be more cost-effective at scale                 | Performance depends on your hardware |

**Hardware Requirements:**

The amount of VRAM (GPU memory) you need depends on the model size:

- **Minimum (8GB VRAM):** Can run 7B parameter models like `llama3.2:7b` or `gemma2:7b`
  - Works for basic chat functionality
  - May struggle with complex financial analysis
  
- **Recommended (16GB+ VRAM):** Can run 13B-14B parameter models like `llama3.1:13b` or `qwen2.5:14b`
  - Good balance of performance and hardware requirements
  - Handles most financial queries well
  
- **Ideal (24GB+ VRAM):** Can run 30B+ parameter models or run smaller models with higher precision
  - Best quality responses
  - Complex reasoning about financial data
  
**CPU-only inference:** Possible but extremely slow (10-100x slower). Not recommended for production use.

**When to use:**
- Privacy is critical (regulated industries, sensitive financial data)
- You have the required hardware
- You're comfortable with technical setup
- You want to minimize ongoing costs
- You need offline functionality

## Cloud Providers

Sure supports any OpenAI-compatible API endpoint. Here are tested providers:

### OpenAI (Primary Support)

```bash
OPENAI_ACCESS_TOKEN=sk-proj-...
# No other configuration needed

# Optional: Request timeout in seconds (default: 60)
# OPENAI_REQUEST_TIMEOUT=60

# Optional: extra HTTP headers as a JSON object (see "Extra HTTP Headers" below)
# OPENAI_EXTRA_HEADERS='{"x-opencode-session":"{session_id}"}'
```

**Recommended models:**
- `gpt-6.1-sol` - Latest Sol model for complex financial analysis; assistant tools require the native Responses API
- `gpt-6-sol` - Strong reasoning for multi-step financial analysis; use the native OpenAI provider and Responses API for reasoning with function tools
- `gpt-4.1` - Default, best balance of speed and quality
- `gpt-5` - Earlier-generation reasoning model
- `gpt-4o-mini` - Cheaper, good quality

**Pricing:** See [OpenAI Pricing](https://openai.com/api/pricing/)

GPT-6.1 Sol and GPT-6 Sol use the native Responses API for assistant tools.
Leave the custom Base URL setting empty when connecting directly to OpenAI.
GPT-6.1 Sol does not support tool calling in Chat Completions, or the `none`
and `minimal` reasoning efforts. See the [model documentation](https://developers.openai.com/api/docs/models/gpt-6.1-sol).
Increase the LLM context budget for cloud reasoning models; the default 2048-token
context is intended for small local models. PDF import is described in
[PDF import](#pdf-import).

### Anthropic (native)

Sure talks to Anthropic's Messages API directly. It serves chat (streamed), auto-categorization, merchant detection and enhancement, bill setup suggestions, and PDF imports (Claude reads the PDF itself; no vision setting needed).

```bash
LLM_PROVIDER=anthropic
ANTHROPIC_API_KEY=your-anthropic-api-key # pipelock:ignore

# Optional
# ANTHROPIC_MODEL=claude-sonnet-4-6
# ANTHROPIC_MAX_TOKENS=4096
# ANTHROPIC_REQUEST_TIMEOUT=600
# ANTHROPIC_BASE_URL=
```

Or in the UI: **Settings → Server AI → Add provider → Anthropic**, then the key.

| Variable | Default | What it does |
|----------|---------|--------------|
| `LLM_PROVIDER` | `openai` | `anthropic` selects this provider. If the selected provider has no key, Sure uses the other one. While a custom OpenAI-compatible provider is configured (`OPENAI_URI_BASE` with an access token and model), chat still goes to it, so remove those settings when switching. |
| `ANTHROPIC_API_KEY` | — | API key. `ANTHROPIC_ACCESS_TOKEN` also works and wins if both are set. |
| `ANTHROPIC_MODEL` | `claude-sonnet-4-6` | Model for chat and all background jobs. Must start with `claude` unless a base URL is set. |
| `ANTHROPIC_MAX_TOKENS` | `4096` | Reply limit, sent with every request (the Messages API requires one). |
| `ANTHROPIC_REQUEST_TIMEOUT` | `600` | HTTP timeout per call, in seconds. |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | Anthropic-compatible endpoint. Requires `ANTHROPIC_MODEL`. |

How it differs from the OpenAI-compatible provider:

- **The token budget only when you set it.** `LLM_CONTEXT_WINDOW` (default `2048`) does less here:
  - **Every provider:** below `4096`, the chat's system prompt lists accounts and categories only as counts, and the model fetches them with tools.
  - **OpenAI-compatible:** it is also the budget, with `LLM_MAX_RESPONSE_TOKENS`, for sizing auto-categorization, merchant and bill batches, and for chat: once a chat outgrows the window, its oldest turns are left out of the request. On OpenAI's own API that happens only when `LLM_CONTEXT_WINDOW` is set.
  - **Native Anthropic:** background batches are sized to the window only when `LLM_CONTEXT_WINDOW` is set by env or in the settings; the 2048 default doesn't apply, so batches keep their `LLM_MAX_ITEMS_PER_CALL` items, and chat history is sent whole unless the window is set, when its oldest turns are left out as on OpenAI-compatible servers. Set `LLM_CONTEXT_WINDOW` by env (e.g. `200000`) so the prompt lists accounts and categories; its UI field is in the OpenAI panel.
- **The reply limit is always sent.** A reply that needs more than `ANTHROPIC_MAX_TOKENS` is cut off, and on Claude 5 models the model's thinking counts toward it. For background batches Sure splits the batch and asks again; elsewhere raise the limit if long answers come back incomplete.
- **Structured output.** Background features ask for JSON through Anthropic's native structured output, with the same schema OpenAI's strict mode gets; `LLM_JSON_MODE` doesn't apply.
- **Its own timeout.** `ANTHROPIC_REQUEST_TIMEOUT` replaces `OPENAI_REQUEST_TIMEOUT`. `AI_RESPONSE_TIMEOUT` still covers the whole chat turn. `OPENAI_EXTRA_HEADERS` and `OPENAI_SUPPORTS_*` don't apply.

**Bedrock, Vertex and proxies:** `ANTHROPIC_BASE_URL` can point at any endpoint that speaks the Anthropic Messages API, such as a gateway in front of AWS Bedrock or Google Vertex AI. Set `ANTHROPIC_MODEL` to that endpoint's model ID (for Bedrock, e.g. `anthropic.claude-sonnet-4-5-20250929-v1:0`); the `claude` prefix check is skipped. Sure sends the key as an Anthropic API key (`x-api-key`) and doesn't sign AWS or Google requests itself.

### Google Gemini

You can connect to Google Gemini either directly via Google AI Studio's OpenAI-compatible endpoint or via OpenRouter.

**Recommended Gemini models:**

- `gemini-4-argon` - Flagship frontier reasoning model; 1M token context, native multimodal and deep multi-step reasoning for complex financial analysis, code execution, and agentic workflows
- `gemini-3.8-flash` - Best all-around choice; fast, strong reasoning, and reliable tool calling for chat and finance tools
- `gemini-3.5-flash-lite` - Ultra-low cost and fast; ideal for background categorization and merchant detection
- `gemini-3.1-pro-preview` - Best for complex financial analysis, portfolio queries, and multi-year trends
- `gemini-2.5-flash` - Previous-generation budget model; fast and dependable fallback
- `gemini-2.5-pro` - Previous-generation model for complex financial analysis

#### Direct via Google AI Studio

[Google AI Studio](https://aistudio.google.com/) provides direct API access to Gemini models with a free tier and an OpenAI-compatible endpoint:

```bash
OPENAI_ACCESS_TOKEN=your-google-ai-studio-api-key # pipelock:ignore
OPENAI_URI_BASE=https://generativelanguage.googleapis.com/v1beta/openai
OPENAI_MODEL=gemini-3.8-flash
```

#### Via OpenRouter

[OpenRouter](https://openrouter.ai/) provides access to many models including Gemini:

```bash
OPENAI_ACCESS_TOKEN=your-openrouter-api-key
OPENAI_URI_BASE=https://openrouter.ai/api/v1
OPENAI_MODEL=google/gemini-3.8-flash
```

**Why OpenRouter?**
- Single API for multiple providers
- Competitive pricing
- Automatic fallbacks
- Usage tracking

### Anthropic Claude via OpenRouter (OpenAI-compatible)

This route uses the OpenAI-compatible provider and its token budget. To call Anthropic directly, use the [native Anthropic provider](#anthropic-native).

```bash
OPENAI_ACCESS_TOKEN=your-openrouter-api-key
OPENAI_URI_BASE=https://openrouter.ai/api/v1
OPENAI_MODEL=anthropic/claude-3.5-sonnet
```

**Recommended Claude models:**
- `anthropic/claude-sonnet-4.5` - Excellent reasoning, good with financial data
- `anthropic/claude-haiku-4.5` - Fast and cost-effective

### Jev (TypeSafe) for categorization

Jev is a decision model: it picks each transaction's category from your list and reports a calibrated confidence, instead of generating text. It only categorizes; chat, merchant detection and PDF import keep using the LLM provider.

```bash
JEV_API_KEY=...                                        # your TypeSafe key, or your OpenRouter key
# JEV_ENDPOINT=https://api.typesafe.ai/v1/systemone   # the default; or https://openrouter.ai/api/alpha/decisions for Jev through OpenRouter
# JEV_MODEL=jev-latest                                 # the default; ~typesafe/jev-latest through OpenRouter
CATEGORIZATION_PROVIDER=jev                            # or put a Jev model first in the Categories route
```

- **One choice for the instance.** Since v0.7.7 the Jev choice applies to every family on the instance (it was per family before). On upgrade, an instance with one family keeps that family's choice; on an instance with several, every family goes back to the LLM provider until an admin chooses Jev again. Under the Settings UI, **Settings → Server AI** is where you choose it: add Jev under **Add provider**, then turn off **Use chat's models** for Categories and put its model first.
- **Endpoints.** TypeSafe-style endpoints ending in `/v1/systemone` work, including a self-hosted server; Jev through OpenRouter (`https://openrouter.ai/api/alpha/decisions`) works with your OpenRouter key as `JEV_API_KEY` and `JEV_MODEL=~typesafe/jev-latest` (or a version, such as `typesafe/jev-1.14`). OpenRouter's free decisions model is `parallel/decisions-fast:free`, used in the live tests for that route. Other hosted servers that speak the same `/v1/systemone` protocol work the same way, with their own key as `JEV_API_KEY`; for example Decision Models: `JEV_ENDPOINT=https://api.decisionmodels.io/v1/systemone` and `JEV_MODEL=s1-pro` (model list: https://decisionmodels.io/models). Anything else isn't supported: Sure leaves an unsupported endpoint out, logs a warning and categorizes with the LLM provider, and the settings form refuses one.
- **Self-hosted servers.** An `http://` endpoint is treated as a server on your own network, on any host (not only localhost). Sure sends it one request at a time; set `JEV_CONCURRENCY` to send more.
- **Confidence threshold.** Only answers from TypeSafe's Jev are held back by the threshold, since only its confidence has been checked: on its own API (`api.typesafe.ai`), or a model whose name contains `typesafe` elsewhere. Other decision models' answers, and a self-hosted server's, always apply.
- **No failover.** When Jev is chosen and fails, the batch is never sent to the LLM provider instead. A timeout, rate limit or outage is retried later; a rejected key or spent credit ends the run, so start it again once the key or credit is fixed.
- **At most 254 categories.** Jev picks from a list of at most 255 options, one of them "no category", so a family with more categories can't be categorized with Jev: its runs fail and say so.
- **Concurrency and timeout.** Jev answers one transaction per request, so a batch runs as parallel requests: 8 at a time on TypeSafe's API (`JEV_CONCURRENCY`), each with `JEV_REQUEST_TIMEOUT` seconds (default 30).
- **Usage.** Each Jev request is a row in Usage history, grouped per batch.
- **Shadow comparison.** For a household that turned comparisons on, a share of categorization batches also runs on the comparison model, as a separate background job, and the Categories row on **Settings → AI features** shows how often the two agree. Its answers are never applied.

### Other Providers

Any service offering an OpenAI-compatible API should work:
- [Groq](https://groq.com/) - Fast inference, free tier available
- [Together AI](https://together.ai/) - Various open models
- [Anyscale](https://www.anyscale.com/) - Llama models
- [Replicate](https://replicate.com/) - Various models

### Extra HTTP Headers

Some gateways require custom headers on requests to OpenAI-compatible
endpoints (e.g. OpenRouter's `HTTP-Referer`). Set `OPENAI_EXTRA_HEADERS`
to a JSON object mapping header names to values:

```bash
# Single-quoted so the shell does not interpret braces or quotes.
# A value containing the literal {session_id} is replaced with the chat's UUID
# on each chat request, identifying the conversation rather than the install.
# Background AI work (a PDF import, a sync, a rule run) takes the correlation id of its job.
OPENAI_EXTRA_HEADERS='{"x-opencode-session":"{session_id}"}'

# Static value instead — sent unchanged on every OpenAI-provider request:
OPENAI_EXTRA_HEADERS='{"x-opencode-session":"b3f1c2d4-0000-0000-0000-000000000000"}'
```

Behavior:

- A value containing the literal `{session_id}` is substituted with the chat's UUID on each chat request, so requests are attributable per conversation. Background AI requests (PDF import, categorization, merchant detection) take the correlation id of the job that makes them, such as the import or the sync, so one job's requests share a session. For some jobs it is built from the family id (`family:<id>:<feature>`), so separate runs for one family can share a session. A request made outside a job takes its own call id.
- Extra headers are attached to the chat and generation requests of the OpenAI-compatible provider, and to OCR done through a chat model. Embedding requests and native OCR can't carry them (see below).
- Values are stringified: nested JSON objects/arrays become Ruby inspect-style strings, not valid JSON. Header values must be plain strings.
- User headers merge over the client's managed headers — setting `Authorization` here overrides the access token on the model list, health checks, document search embeddings and vector stores. Chat and background AI always send the access token.
- Unset, blank, malformed, or non-object JSON is ignored with an error in the logs; chat keeps working. The raw value is never logged.
- Static headers are sent on OpenAI vector-store calls and on configured OpenAI health probes (model list, chat and tool checks), which use the same client builder. The chat and tool checks also send the session header, filled with the call's own id; the model list check doesn't. Embedding calls and native OCR still refuse a static-header endpoint: RubyLLM can't send headers there. A gateway that requires the header only on embeddings is not supported.
- The value is re-read every time a provider client is built (nothing is cached), but updating the environment requires restarting the app.
- On the settings pages, and in `extra_headers:` in the AI config file, these are a provider's **Extra headers (JSON)**, sent with every request. See below for the two other sets.

#### Headers and household keys

A household can use its own key on one of the server's providers. Each provider then has three sets of headers:

| Box | Who fills it in | Sent with |
|-----|-----------------|-----------|
| **Extra headers (JSON)** on the provider's page (`extra_headers:`) | Super admin | Every request, whoever's key it runs on |
| **Headers for the server's key only (JSON)** below it (`server_key_headers:`) | Super admin | Only requests on the server's key |
| **Extra headers (JSON)** under **Our key** on **Settings → AI features** | Household admin | Only that household's requests on its own key |

- **Put your own account's headers in the second box,** such as `Authorization` or Kilo's `{"X-KiloCode-OrganizationId": "your-id"}`. In the first, they go out with a household's key too, and an `Authorization` there replaces that key wherever the list above says it overrides the access token.
- A household on its own Kilo organization puts that organization's ID in its own box.
- If a household sets a header that's also in the first box, the first box's value is sent. Names ignore case.
- Household admins can't see that the server has headers.
- The second box isn't shown for an agent or a server on your own network, since households can't use their own key there. Jev is sent no extra headers.

**To enter a key for someone else,** such as a parent who shares your server, a super admin can act as them:

1. Open any page with `?admin=true` at the end of its address. A bar appears at the top.
2. Enter that person's user ID and choose **Request Impersonation**. They must be an admin of their household. No page shows the ID; to find it: `docker compose exec web bin/rails runner 'puts User.find_by(email: "them@example.com").id'`.
3. They sign in and choose **Approve**.
4. Choose their session in the bar, then **Join**. On **Settings → AI features**, enter the key under **Our key**.
5. Choose **Leave** when you're done.

## Local LLM Setup (Ollama)

[Ollama](https://ollama.ai/) is the recommended tool for running LLMs locally.

### Installation

1. Install Ollama:
   ```bash
   # macOS
   brew install ollama
   
   # Linux
   curl -fsSL https://ollama.com/install.sh | sh
   
   # Windows
   # Download from https://ollama.com/download
   ```

2. Start Ollama:
   ```bash
   ollama serve
   ```

3. Pull a model:
   ```bash
   # Smaller, faster (requires 8GB VRAM)
   ollama pull gemma2:7b
   
   # Balanced (requires 16GB VRAM)
   ollama pull llama3.1:13b
   
   # Larger, more capable (requires 24GB+ VRAM)
   ollama pull qwen2.5:32b
   ```

### Configuration

Configure Sure to use Ollama:

```bash
# Dummy token (Ollama doesn't need authentication)
OPENAI_ACCESS_TOKEN=ollama-local

# Ollama API endpoint
OPENAI_URI_BASE=http://localhost:11434/v1

# Model you pulled
OPENAI_MODEL=llama3.1:13b

# Raise this for large-context local models so auto-categorize and merchant detection
# have enough prompt budget for categories + schemas before transaction rows are added.
LLM_CONTEXT_WINDOW=8192

# Slow local models often need a longer per-request HTTP timeout once the prompt budget issue is fixed.
OPENAI_REQUEST_TIMEOUT=180

# Chained tool calls per turn. Each iteration is another call to the model, so
# lowering this is the cheapest way to keep a turn inside the timeout below.
ASSISTANT_MAX_TOOL_CALL_ITERATIONS=2

# Whole-turn budget before the chat gives up and shows a "no response" error.
# Tool-call rounds display nothing, so this covers every call the turn makes,
# not just the first token.
# Size it as a sum:
#   (1 + ASSISTANT_MAX_TOOL_CALL_ITERATIONS) * OPENAI_REQUEST_TIMEOUT
#     + tool execution
# Here (1 + 2) * 180 = 540s of model time, plus headroom, so 720.
AI_RESPONSE_TIMEOUT=720
```

**Important:** When using Ollama or any custom provider:
- You **must** set `OPENAI_MODEL` - the system cannot default to `gpt-4.1` as that model won't exist in Ollama
- The `OPENAI_ACCESS_TOKEN` can be any non-empty value (Ollama ignores it)
- If you don't set a model, chats will fail with a validation error
- Auto-categorization uses a conservative default `LLM_CONTEXT_WINDOW=2048`, so large category lists or schemas can exhaust the prompt budget before any transactions are sent
- Ollama caps each model's context at **4096 tokens by default** and truncates longer requests silently. Sure sends the assistant's tool definitions with every request, so a small context can cut off tool results mid-turn and the assistant then answers that it has no financial data even though `get_accounts` runs fine. Set the context to at least `LLM_CONTEXT_WINDOW` plus headroom for tool definitions, tool results, and the reply. Sure talks to Ollama's OpenAI-compatible endpoint, which cannot set `num_ctx` per request — bake the limit into the model with a Modelfile (`PARAMETER num_ctx 16384`, then `ollama create` a model from it and point `OPENAI_MODEL` at that model) or set the server-wide default by starting `ollama serve` with `OLLAMA_CONTEXT_LENGTH=16384` — and raise the two together if long chats or large batches come back truncated
- If requests start timing out after raising `LLM_CONTEXT_WINDOW`, increase `OPENAI_REQUEST_TIMEOUT` too; these are separate limits. Under the Settings UI, it's the timeout on the provider's page, from **Settings → Server AI**.
- Replies stream as they're written, but a turn that chains tool calls shows "Thinking…" through every round, since tool-call responses have no text to display. A server that can't stream needs `OPENAI_SUPPORTS_STREAMING=false`: the reply then appears only once it's whole, and a turn that runs out of tool rounds fails instead of answering without tools. With Docker Compose, the worker reads it from the `x-rails-env` block; a compose file from an older release needs `OPENAI_SUPPORTS_STREAMING: ${OPENAI_SUPPORTS_STREAMING:-true}` added there. If the chat errors while your model is clearly still working, raise `AI_RESPONSE_TIMEOUT` or lower `ASSISTANT_MAX_TOOL_CALL_ITERATIONS`; `OPENAI_REQUEST_TIMEOUT` alone will not help. `AI_RESPONSE_TIMEOUT` has to cover the whole turn, so size it as `(1 + ASSISTANT_MAX_TOOL_CALL_ITERATIONS) × OPENAI_REQUEST_TIMEOUT` plus tool execution — a sum, not simply a larger number than the per-call limit
- AI jobs run one at a time by default (`RAILS_AI_MAX_THREADS=1`), which suits a local model with one slot; see [Where AI jobs run](#where-ai-jobs-run-sidekiq-lanes) before raising it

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

See [Testing and Evaluation](#testing-and-evaluation) for more structured comparisons. Categorization scores are not a substitute for testing financial chat and tool use on your own workload.

### Docker Compose Example

```yaml
services:
  sure:
    environment:
      - OPENAI_ACCESS_TOKEN=ollama-local
      - OPENAI_URI_BASE=http://ollama:11434/v1
      - OPENAI_MODEL=llama3.1:13b
      - LLM_CONTEXT_WINDOW=8192
      - OPENAI_REQUEST_TIMEOUT=180
    depends_on:
      - ollama
  
  ollama:
    image: ollama/ollama:latest
    ports:
      - "11434:11434"
    environment:
      - OLLAMA_CONTEXT_LENGTH=${OLLAMA_CONTEXT_LENGTH:-16384} # must cover LLM_CONTEXT_WINDOW plus tool definitions and the reply
    volumes:
      - ollama_data:/root/.ollama
    # Uncomment if you have an NVIDIA GPU
    # deploy:
    #   resources:
    #     reservations:
    #       devices:
    #         - driver: nvidia
    #           count: 1
    #           capabilities: [gpu]

volumes:
  ollama_data:
```

## Model Recommendations

For self-hosted chat, see [Improving local model accuracy](#improving-local-model-accuracy) for model-versus-context tradeoffs and a repeatable comparison checklist.

> [!CAUTION]
> **REMINDER:** Only `gpt-4.1` was ever supported prior to `v0.6.5-alpha*` builds!

> 👉 Help us by taking a structured approach to your testing of the models mentioned below. 🙏

### For Chat Assistant

The AI assistant needs to understand financial context and perform **function/tool** calling:

**Cloud:**
- **Best:** `gpt-4.1` or `gpt-5` - Most reliable, best function calling
- **Good:** `anthropic/claude-4.5-sonnet` - Excellent reasoning
- **Budget:** `google/gemini-2.5-flash` - Fast and affordable

**Local:**
- **Best:** `qwen3-30b` - Strong function calling and reasoning (24GB+ VRAM, 14GB at 3bit quantised )
- **Good:** `openai/gpt-oss-20b` - Solid performance (12GB VRAM)
- **Budget:** `qwen3-8b`, `llama3.1-8b` - Minimal hardware (8GB VRAM), still supports tool calling

### For Auto-Categorization

Transaction categorization doesn't require function calling:

**Cloud:**
- **Best:** Same as chat - `gpt-4.1` or `gpt-5`
- **Budget:** `gpt-4o-mini` - Much cheaper, still very accurate

**Local:**
- Any model that works for chat will work for categorization
- This is less demanding than chat, so smaller models may suffice
- Some models don't support structured outputs, please validate when using.

### For Merchant Detection

Similar requirements to categorization:

**Cloud:**
- Same recommendations as auto-categorization

**Local:**
- Same recommendations as auto-categorization

## Configuration via Settings UI

On a self-hosted install, whoever manages instance settings (the super admin, or the one family's
admin on a single-family install) configures AI on these pages. They're editable while the
Settings UI is the source; under `AI_CONFIG` or the deprecated environment variables they show the
configuration read-only, with a banner saying where it comes from.

- **Settings → Server AI.** Everything the server's AI runs on, on one page:
  - **Providers.** A cloud company, a server on your own network, or an agent. **Add provider** lists
    the presets in `config/ai/presets` and finds one by its name or by a model it brings. It asks only
    for what connecting needs; the name, timeout, JSON mode and other settings are on the provider's
    own page afterwards. A key is never shown back; leave the field as it is to keep it. Each
    provider has a **monthly limit**: once that month's estimated spend reaches it, its paid models
    stop until the 1st (UTC), and its models priced at $0 keep running. A model Sure has no price
    for counts as paid, since its spend can't be counted.
  - **Add a model** loads the provider's own list. A model Sure knows is added with what it can do
    already filled in. For any other, choose **Set up** and say what it can do. If the list can't
    load, type the name.
  - **Models for each feature.** Chat has a list of models, tried in order. Categories, Merchants,
    Bills and PDF import each have **Use chat's models**, which is on to begin with: they use the
    same models and thinking, and change when chat does. Turn it off to give a feature a list of its
    own. A model that can't do the feature is skipped. **Thinking** sets how much a model
    thinks for that feature, for models that can.
  - **Chat replies** holds the time limit, the rounds of lookups and **Answer chat first**.
- **Settings → Documents.** Where documents are indexed for search: this server's database
  (pgvector) with an embedding model you choose, or a provider that keeps whole files, such as
  OpenAI. Sure can't use Qdrant yet.

On these pages a *provider* is an entry under `endpoints` in the AI config file, and *Models for each
feature* are its `routes`. In the file each feature's own list is always the one used.

**A model server on the Docker host** (Ollama, LM Studio or llama.cpp running beside Docker
rather than in it, #4649) is a provider like any other: choose it under **Add provider** and give the
address `http://host.docker.internal:11434/v1` (Ollama's port). Add its models, including an
embedding model such as `nomic-embed-text` if documents should be indexed there, then choose
**Use for chat** on its page, and the embedding model on **Settings → Documents**. On Linux, give the
`web` and `worker` services `extra_hosts: ["host.docker.internal:host-gateway"]`; behind the bundled
proxy, add `host.docker.internal` to `NO_PROXY`.

Each family's admin decides on **Settings → AI features** whether chat is used in Sure and whether an
agent answers it, and whether a share of categorization is compared with a second model. With preview
features on, the confidence threshold is there too.

**A household's own models, keys and limit.** On **Settings → AI features**, a household admin can also:

- **Choose our own** models for any feature (except document search), from the server's and the
  household's, with their own order and thinking. **Use chat's models** works as it does for the
  server: it follows the household's chat models when it has its own, else the server's. **Use the
  server's models** goes back. A feature whose last model is removed stops: it never moves to the
  server's models by itself, which may send data somewhere the household didn't choose.
- **Add our key** to any outside provider the server lists (not one on your own network, or an
  agent). Every call the household makes to it then uses that key, document search included, and it
  pays for them. A saved key is checked on an AI worker. The household can then add models of its
  own there, picked from the provider's list; they always run on its key.
- Set **our limit** on what its own keys may spend each month.

**With one household**, these are the server's own settings, so AI features shows the server's models
instead, and hides the household's keys and limit. They appear for both households when another
joins, and nothing the first one runs changes.

A super admin sets each household's limit on the server's keys on **Settings → Server AI**, under
Household limits. It shows each household's spend on the server's keys, never its own keys or spend.
Deleting a provider or model also deletes the household keys, models and places in lists that need it;
the delete dialog says how many, and **Settings → Debug logs** records it. Renaming a provider in the AI
config file counts as deleting it.

**Give the `web` and `worker` containers the same AI variables** when an AI config file or the
deprecated environment variables configure AI: each process reads its own environment. The pages'
configuration is shared by both.

**Which AI features are available** is decided in one place for every feature except chat, from
the same settings: a button, rule action or MCP tool appears only when a configured model can do
the work. For example, **Enhance merchants** appears on an install with only an Anthropic key, as
merchant enhancement runs on Anthropic too.

Chat, and the buttons that open it (the Bills AI review and prompt chips, **Review with AI** and
**Dig in with AI**), keep their own check: the user's AI switch and a configured provider. They can
appear when a custom endpoint has no model, or when chat doesn't accept the configured model, and
then every chat turn fails with an error.

## External AI Assistant

Instead of using the built-in LLM (which calls OpenAI or a local model directly), you can delegate chat to an **external AI agent**. The agent receives the conversation, can call back to Sure's financial data via MCP, and streams a response.

This is useful when:
- You have a custom AI agent with domain knowledge, memory, or personality
- You want to use a non-OpenAI-compatible model (the agent translates)
- You want to keep LLM credentials and logic outside Sure entirely

> [!IMPORTANT]
> **Each family turns this on for itself** on **Settings → AI features**, under Chat: "Let &lt;agent&gt; answer chats". The switch appears once the server has an agent.

> [!NOTE]
> The external assistant handles **chat only**. Auto-categorization and merchant detection still use the OpenAI-compatible provider (`OPENAI_ACCESS_TOKEN`). See [Architecture: Two AI Pipelines](#architecture-two-ai-pipelines) for details.

### How It Works

1. User sends a message in the Sure chat UI
2. Sure sends the conversation to your agent's API endpoint (OpenAI chat completions format)
3. Your agent processes it using whatever LLM, tools, or context it needs
4. Your agent can call Sure's `/mcp` endpoint for financial data and actions (accounts, transactions, balance sheet, budgets, file search, statement import, goals)
5. Your agent streams the response back to Sure via Server-Sent Events (SSE)

The agent's API must be **OpenAI chat completions compatible**: accept `POST` with a `messages` array, return SSE with `delta.content` chunks.

### Configuration

Configure via the UI or environment variables:

**Settings UI:**
1. Go to **Settings → Server AI → Add provider** and choose **Hermes** or **OpenClaw** (also for AlphaClaw), or **Set up an agent** for any other
2. Enter its address and key, then choose its model from the list it offers
3. Give it a connection back to Sure, so it can look things up (see [MCP Callback Endpoint](#mcp-callback-endpoint))
4. Each family that should use it turns on **Let &lt;agent&gt; answer chats** on **Settings → AI features**

With several agents, the first answers and the next takes over if it's down. Their order is on **Settings → Server AI**. Who may use an agent, and which of OpenClaw's agents answers, are on the agent's own page.

**Environment variables:**
```bash
EXTERNAL_ASSISTANT_URL=https://your-agent/v1/chat/completions
EXTERNAL_ASSISTANT_TOKEN=your-api-token
EXTERNAL_ASSISTANT_AGENT_ID=main                 # Optional, defaults to "main"
EXTERNAL_ASSISTANT_ALLOWED_EMAILS=user@example.com  # Optional, comma-separated allowlist
```

When environment variables are set, the corresponding UI fields are disabled (env takes precedence).

Each Sure chat is its own session on the agent. OpenClaw gets `x-openclaw-session-key: sure-chat-<chat id>`, with the agent named in `x-openclaw-agent-id`. For any other agent, the header under **Extra headers** on its page does this, with `{session_id}` standing for the chat's id; the Hermes preset sends `X-Hermes-Session-Id`. The agent answers with its own instructions and calls Sure through the MCP endpoint below. Its first answer in a new session can take minutes on a local model, so a turn waits at least 15 minutes, or `AI_RESPONSE_TIMEOUT` if that is longer. `EXTERNAL_ASSISTANT_SESSION_KEY` is no longer read.

### MCP Callback Endpoint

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

### OpenClaw Gateway Example

[OpenClaw](https://github.com/openclaw/openclaw) is an AI agent gateway that exposes agents as OpenAI-compatible endpoints. If your agent runs behind OpenClaw, configure it like this:

```bash
EXTERNAL_ASSISTANT_URL=http://your-openclaw-host:18789/v1/chat/completions
EXTERNAL_ASSISTANT_TOKEN=your-gateway-token
EXTERNAL_ASSISTANT_AGENT_ID=your-agent-name
```

**OpenClaw setup requirements:**
- The gateway must have `chatCompletions.enabled: true` in its config
- The agent's MCP config must point to Sure's `/mcp` endpoint with the correct `MCP_API_TOKEN`
- The URL format is always `/v1/chat/completions` (OpenAI-compatible)
- With OpenClaw 2026.11 and a smaller model, show the model Sure's tools directly. Tool Search, on by default, keeps MCP tools out of the prompt until the model searches for them; a model that doesn't search answers that it has no Sure tools. Turning it off alone adds every OpenClaw tool too, which can overflow a 64k context, so keep only a minimal set besides:

  ```json5
  tools: { profile: "minimal", alsoAllow: ["bundle-mcp"], toolSearch: false }
  ```

  To check, start a new OpenClaw session (an old one repeats its earlier answers) and look for `tools/call` requests to `/mcp` in Sure's log.
- Through Pipelock's MCP proxy, use Pipelock 3.7 or later. Earlier versions answer Sure's `405` to the optional `GET /mcp` stream with a `502`.

**Kubernetes in-cluster example** (agent in a different namespace):
```bash
# URL uses Kubernetes DNS: <service>.<namespace>.svc.cluster.local:<port>
EXTERNAL_ASSISTANT_URL=http://my-agent.my-namespace.svc.cluster.local:18789/v1/chat/completions
```

#### Giving the agent a long-term memory of its own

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

### Security with Pipelock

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

### Network Policies (Kubernetes)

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

### Access Control

Use `EXTERNAL_ASSISTANT_ALLOWED_EMAILS` to restrict which users can use the external assistant. When set, only users whose email matches the comma-separated list will see the AI chat. When blank, all users can access it.

### Docker Compose Example

```yaml
x-rails-env: &rails_env
  EXTERNAL_ASSISTANT_URL: https://your-agent/v1/chat/completions
  EXTERNAL_ASSISTANT_TOKEN: your-api-token
  MCP_API_TOKEN: your-mcp-token          # For agent callback
  MCP_USER_EMAIL: user@example.com        # User the agent acts as
```

Or configure the assistant via the Settings UI after startup (MCP env vars are still required for callback).

## Assistant Architecture

This section is for contributors. Chat runs on RubyLLM's persisted chat (`acts_as_chat`, `acts_as_message`); Sure decides what each turn runs on and when it stops.

### One turn

1. `Chat#ask_assistant_later` saves the person's message, or queues it while a reply runs, and enqueues `ChatResponseJob`.
2. The job runs `Ai::Conversation#respond` on the chat lane. It asks the router for the chat route (`Ai.plan(:chat, ...)`), then runs one turn through the route's transport (`converse`), failing over to the next route only before the first chunk.
3. RubyLLM runs the turn: the claim on the chat, the tool calls, a Stop (`Chat#stop!`), and resuming an unfinished round after a worker dies (`ChatResumeJob`).
4. A failure, a Stop or the deadline leaves `chats.reply_error`, which the chat shows with Retry.

The family's chat mode (`families.assistant_type`) picks the route:

- **builtin:** the configured LLM, with Sure's system prompt and its functions as tools (`Ai::Conversation::SureTool`).
- **external:** the agent endpoint built from the `EXTERNAL_ASSISTANT_*` settings. It runs its own prompt and tools and reaches Sure through `/mcp`, so the turn sends neither. Each chat is its own session on the agent.
- **Chat row off:** no in-app chat (`Ai::Consent` denies it with `no_family_consent`); MCP is unaffected.

Every chat entry point declares `requires_ai :chat`, so the pages, the API and the router give the same answer.

### Function Registry

`Assistant.function_classes(user = nil)` centralizes all available financial
tools. The full list lives in `app/models/assistant.rb` (not repeated here;
it drifts). Passing a user matters: preview tools
(`PREVIEW_FUNCTION_CLASSES`) are appended only when that user has preview
features enabled.

These functions are:
- Used by the builtin assistant as tools
- Exposed via the MCP endpoint for external agents
- Defined in `app/models/assistant/function/`

### Tool rounds

- The cap counts **rounds** (model round-trips), not individual calls;
  parallel calls in one round count once. Default 8, override with
  `ASSISTANT_MAX_TOOL_CALL_ITERATIONS`. After the last round the model
  answers once more without tools, so the chat gets an answer.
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
configured context window is below 4096 tokens.

A family admin can replace the static half on **Settings → AI features**, under Chat → Prompt,
without a redeploy; see [Custom System Prompts](#custom-system-prompts).

### Pipelock Integration

For external assistants, Pipelock can scan traffic:
- **Outbound:** Sure -> agent (via `HTTPS_PROXY`)
- **Inbound:** Agent -> Sure /mcp (via MCP reverse proxy on port 8889)

See the [External AI Assistant](#external-ai-assistant) and [Pipelock](pipelock.md) documentation for configuration.

## AI Cache Management

Sure caches AI-generated results (like auto-categorization and merchant detection) to avoid redundant API calls and costs. However, there are situations where you may want to clear this cache.

### What is the AI Cache?

When AI rules process transactions, Sure stores:
- **Enrichment records**: Which attributes were set by AI (category, merchant, etc.)
- **Attribute locks**: Prevents rules from re-processing already-handled transactions

This caching means:
- Transactions won't be sent to the LLM repeatedly
- Your API costs are minimized
- Processing is faster on subsequent rule runs

### When to Reset the AI Cache

You might want to reset the cache when:

1. **Switching LLM models**: Different models may produce better categorizations
2. **Improving prompts**: After system updates with better prompts
3. **Fixing miscategorizations**: When AI made systematic errors
4. **Testing**: During development or evaluation of AI features

> [!CAUTION]
> Resetting the AI cache will cause all transactions to be re-processed by AI rules on the next run. This **will incur API costs** if using a cloud provider.

### How to Reset the AI Cache

**Via UI (Recommended):**
1. Go to **Settings** → **Rules**
2. Click the menu button (three dots)
3. Select **Reset AI cache**
4. Confirm the action

The cache is cleared asynchronously in the background. You'll see a confirmation message when the process starts.

**Automatic Reset:**
The AI cache is automatically cleared for all users when the OpenAI model setting is changed. This ensures that the new model processes transactions fresh.

### What Happens When Cache is Reset

1. **AI-locked attributes are unlocked**: Transactions can be re-enriched
2. **AI enrichment records are deleted**: The history of AI changes is cleared
3. **User edits are preserved**: If you manually changed a category after AI set it, your change is kept

### Cost Implications

Before resetting the cache, consider:

| Scenario | Approximate Cost |
|----------|------------------|
| 100 transactions | $0.05-0.20 |
| 1,000 transactions | $0.50-2.00 |
| 10,000 transactions | $5.00-20.00 |

*Costs vary by model. Use `gpt-4o-mini` for lower costs.*

**Tips to minimize costs:**
- Use narrow rule filters before running AI actions
- Reset cache only when necessary
- Consider using local LLMs for bulk re-processing

## Observability with Langfuse

Sure includes built-in support for [Langfuse](https://langfuse.com/), an open-source LLM observability platform.

### What is Langfuse?

Langfuse helps you:
- Track all LLM requests and responses
- Monitor costs per request
- Measure response latency
- Debug failed requests
- Analyze usage patterns
- Optimize prompts based on real data

### Setup

1. Create a free account at [Langfuse Cloud](https://cloud.langfuse.com/) or [self-host Langfuse](https://langfuse.com/docs/deployment/self-host)

2. Get your API keys from the Langfuse dashboard

3. Configure Sure:
   ```bash
   LANGFUSE_PUBLIC_KEY=pk-lf-...
   LANGFUSE_SECRET_KEY=sk-lf-...
   LANGFUSE_HOST=https://cloud.langfuse.com  # or your self-hosted URL
   ```

4. Restart Sure

Sure sends completed observations through Langfuse's v4 OpenTelemetry ingestion path. Existing keys and host settings still apply. See the [Langfuse migration and validation notes](langfuse.md#langfuse-v4) before upgrading an existing project.

All LLM operations will now be logged to Langfuse, including:
- Chat messages and responses
- Auto-categorization requests
- Merchant detection
- Token usage and costs
- Response times

### Langfuse Features in Sure

- **Automatic tracing:** Every LLM call is automatically traced
- **Session tracking:** Chat sessions are tracked with a unique session ID
- **User anonymization:** User IDs are hashed before sending to Langfuse
- **Cost tracking:** Token usage is logged for cost analysis
- **Error tracking:** Failed requests are logged with error details

### Viewing Traces

1. Go to your Langfuse dashboard
2. Navigate to **Traces**
3. You'll see traces for:
   - `openai.chat_response` - Chat assistant interactions
   - `openai.auto_categorize` - Transaction categorization
   - `openai.auto_detect_merchants` - Merchant detection

### Privacy Considerations

**What's sent to Langfuse:**
- Prompts and responses
- Model names
- Token counts
- Timestamps
- Session IDs
- Hashed user IDs (not actual user data)

**What's NOT sent:**
- User email addresses
- User names
- Unhashed user IDs
- Account credentials

**For maximum privacy:** Self-host Langfuse on your own infrastructure.

### Tracing modes: content or metadata

AI calls made through Sure's AI transports are traced in one of two modes, never both. Health
checks aren't traced in either: they carry no family data. **System health → AI** shows the web
process's mode and the host that gets the traces, and each worker's mode. The mode follows the variables you already set:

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
raised before a request is sent.

### Usage: one row per request, shown per call

**Settings → AI features** shows a family admin what AI cost this month, with each feature's cost on its
row. **Usage history** there (`/settings/ai/usage`) shows what each feature used on each model, this
month or between two dates: calls, tokens, cost and cost per call, with comparison (shadow) runs on
rows of their own. A model without a known price shows "N/A", not zero. If the household added its
own keys, the cost is split between them and the server's. The month is the one the spending limits
count, from the 1st in UTC.

A super admin sees the same table for each household on **Settings → Server AI**, under
**Household limits**, for this month and the server's keys only. It's there once a second household
exists, or a limit is set for the only one. To see why a household reached its limit, look for comparison runs that could
be turned off, and for a costly model on a feature that a cheaper one could do.

Below the totals, the usage page shows one row per AI call. A call that took several requests (a retried
`429` or `503`, for example) opens to show each request with its status, tokens, cost and error,
and the totals count calls. If you query the `llm_usages` table yourself, group by
`COALESCE(call_id, id)` to count calls: older rows, and rows from features that don't use the
transports, have no `call_id` and are calls of one request.

Upgrading renames old `operation` values in `llm_usages` to the feature keys used since the routing
table, so a feature's history isn't split: `auto_categorize` becomes `categorize`,
`auto_detect_merchants` `detect_merchants`, `enhance_provider_merchants` `enhance_merchants`,
`suggest_bill_setup` `bill_setup`, and `process_pdf`, `process_pdf_vision` and
`extract_bank_statement` all become `extract_pdf`. Update your own queries to match. The rename
can't be undone, because three names became one. The pages' old addresses, `/settings/llm_usage`
and `/settings/ai_prompts`, redirect for one release, the second to **AI features**, where each
prompt is now linked.

### Outbound proxy

Sure resolves the proxy once for its AI clients: `HTTPS_PROXY`, then `HTTP_PROXY`, whatever the
scheme of the server it calls, honouring `NO_PROXY` (CIDR blocks such as `10.0.0.0/8` included).
Loopback addresses (`127.0.0.0/8`, `::1`, `localhost`) never go through the proxy. `NO_PROXY`
matches a host exactly as written: `127.0.0.1` doesn't cover `localhost`.

This covers the OpenAI and OpenAI-compatible clients, the external assistant, and the AI health
probes. Anthropic's client library takes no proxy setting, so native Anthropic calls that don't
use the transports go direct, unless `HTTP_PROXY` is set (the only variable that library reads).

## Testing and Evaluation

### Manual Testing

Test your AI configuration:

1. Go to the Chat interface in Sure
2. Try these test prompts:
   - "Show me my total spending this month"
   - "What are my top 5 spending categories?"
   - "How much do I have in savings?"

3. Verify:
   - Responses are relevant
   - Function calls work (you should see "Analyzing your data..." briefly)
   - Numbers match your actual data

### Automated Evaluation

Sure doesn't currently include automated evals, but you can build them using Langfuse:

1. **Collect baseline responses:** Run test prompts and save responses
2. **Create evaluation dataset:** Use Langfuse datasets feature
3. **Run evaluations:** Test new models/prompts against the dataset
4. **Compare results:** Use Langfuse's comparison tools

### Benchmarking Models

To compare models for your use case:

1. **Speed Test:**
   - Send the same prompt to different models
   - Measure time to first token (TTFT)
   - Measure overall response time

2. **Quality Test:**
   - Create a set of 10-20 realistic financial questions
   - Get responses from each model
   - Manually rate accuracy and helpfulness

3. **Cost Test:**
   - Calculate cost per interaction based on token usage
   - Factor in your expected usage volume
   - Consider speed vs. cost tradeoffs

### Example Evaluation Queries

Good test queries that exercise different capabilities:

- **Simple retrieval:** "What's my checking account balance?"
- **Aggregation:** "Total spending on restaurants last month?"
- **Comparison:** "Am I spending more or less than last year?"
- **Analysis:** "What are my biggest expenses this quarter?"
- **Forecasting:** "Based on my spending, when will I reach $10k savings?"

## Cost Considerations

### Cloud Costs

Sure records each call's cost as RubyLLM prices it: the provider's reported cost
when it sends one (OpenRouter does), otherwise the call's tokens at the prices in
RubyLLM's model registry, including its long-context, cache and batch tiers. The
registry ships with the `ruby_llm` gem, so prices move with Sure's releases; each
AI worker loads the gem's list into the database when it starts on a new version.

A model whose price RubyLLM doesn't know, or that you pay differently for, can carry
its own: `prices:` on the model in the [AI config file](#the-ai-config-file), in USD
per million tokens.

```yaml
models:
  - name: claude-haiku-4-5   # the anthropic preset's own entry, with these prices
    prices: { input: 0.8, output: 4, cache_read: 0.08, cache_write: 1 }
```

A rate left out keeps RubyLLM's; cached tokens with no rate of their own cost the
input rate. RubyLLM's prices are the ones its registry lists for the endpoint's
provider: its preset's, or the one its URL belongs to (`https://api.mistral.ai/v1` is
Mistral). Any other OpenAI-compatible URL takes OpenAI's prices for models with
OpenAI's names, so set `prices:` there if the gateway charges differently. The same
model can cost differently on two endpoints.

A model with no known price shows N/A and isn't counted in cost totals. A changed
price applies from the next call. Saved costs are not recalculated, and estimates
exclude regional premiums, other service tiers, tool charges and per-page OCR prices.

**Typical usage:**
- Chat message: 500-2000 tokens (input) + 100-500 tokens (output)
- Auto-categorization: 1000-3000 tokens per 25 transactions
- Cost per chat message: about $0.0018-0.008 for GPT-4.1 at the token counts above

**Optimization tips:**
1. Use `gpt-4o-mini` for categorization
2. Use Langfuse to identify expensive prompts
3. Cache results when possible
4. Consider local LLMs for high-volume operations

### Local Costs

**One-time costs:**
- GPU hardware: $500-2000+ depending on VRAM needs
- Setup time: 2-8 hours

**Ongoing costs:**
- Electricity: ~$0.10-0.50 per hour of GPU usage
- Maintenance: Occasional updates and monitoring

**Break-even analysis:**

If you process 10,000 messages/month:
- Cloud (gpt-4.1): ~$200-500/month
- Local (amortized): ~$50-100/month after hardware cost
- Break-even: 6-12 months depending on hardware cost

**Recommendation:** Start with cloud, switch to local if costs exceed $100-200/month.

### Hybrid Approach

You can mix providers:

```python
# Example: Use local for categorization, cloud for chat
# Categorization (high volume, lower complexity)
CATEGORIZATION_PROVIDER=ollama
CATEGORIZATION_MODEL=gemma2:7b

# Chat (lower volume, higher complexity)
CHAT_PROVIDER=openai
CHAT_MODEL=gpt-4.1
```

**Note:** Sure currently uses a single provider for all operations, but this could be customized.

## Troubleshooting

### "Messages is invalid" Error

**Symptom:** Cannot start a chat, see validation error

**Cause:** Using a custom provider (like Ollama) without setting `OPENAI_MODEL`

**Fix:**
```bash
# Make sure all three are set for custom providers
OPENAI_ACCESS_TOKEN=ollama-local  # Any non-empty value
OPENAI_URI_BASE=http://localhost:11434/v1
OPENAI_MODEL=your-model-name  # REQUIRED!
```

### Model Not Found

**Symptom:** Error about model not being available

**Cloud:** Check that you're using a valid model name for your provider

**Local:** Make sure you've pulled the model:
```bash
ollama list  # See what's installed
ollama pull model-name  # Install a model
```

### Chat Fails With a Bare "404" (Model Without Function Calling)

**Symptom:** The assistant answers every message with an unexplained `404` (or
another opaque provider error), while the same endpoint and model work for
auto-categorization.

**Cause:** The assistant reads accounts, transactions, and holdings through
function calls, so every chat request carries a `tools` payload. A model
without function-calling support rejects it — OpenRouter answers `404` for
models such as `tngtech/deepseek-r1t2-chimera:free`.

**Confirm it:** Open **Settings → Server AI** and click **Run checks**. Under the
provider, **Tools** says *The server refuses tools for this model* when the server
answered a plain chat but rejected the same request carrying tools, and *The
model answered without calling the tool* when it answered with text instead.

**Fix:** Set `OPENAI_MODEL` to a model your provider documents as supporting
tools/function calling — see [For Chat Assistant](#for-chat-assistant) above —
then run the checks again. Free tiers are a poor place to look: providers
commonly log their prompts and completions for training, and the assistant
sends your accounts, transactions, and holdings in every tool call.

### "Fixed prompt tokens exceed context budget"

**Symptom:** Auto-categorization or merchant detection fails immediately with an error like:

```text
Fixed prompt tokens (2108) exceed context budget (1280)
```

**Cause:** Sure computes the usable prompt budget as:

```text
context_window - max_response_tokens - system_prompt_reserve
```

The defaults are conservative:
- `LLM_CONTEXT_WINDOW=2048`
- `LLM_MAX_RESPONSE_TOKENS=512`

That leaves about `1500` input tokens. On local or custom models, the fixed prompt can already exceed that budget once you include Sure's instructions, category taxonomy, and schema payloads.

**Fix:**
```bash
LLM_CONTEXT_WINDOW=8192
```

Then restart both `web` and `worker` so the new env var is loaded. If you are using Docker Compose, make sure your compose file forwards `LLM_CONTEXT_WINDOW` into the containers.

### Slow Responses

**Symptom:** Long wait times for AI responses

**Cloud:**
- Switch to a faster model (e.g., `gpt-4o-mini` or `gemini-2.0-flash-exp`)
- Check your internet connection
- Verify provider status page

**Local:**
- Check GPU utilization (should be near 100% during inference)
- Try a smaller model
- Ensure you're using GPU, not CPU
- Check for thermal throttling
- If you see `Net::ReadTimeout` after fixing the context budget, raise `OPENAI_REQUEST_TIMEOUT` (for example `180`)

### Chat Errors While the Model Is Still Generating

**Symptom:** The chat shows "Thinking…" for a while, then an error saying the assistant is not available — but the model does produce a reply and Usage history shows tokens were generated.

**Cause:** Three settings interact here, measured over different spans:

- `OPENAI_REQUEST_TIMEOUT` (default `60`) — applies to **each HTTP call** to the model, on its own.
- `ASSISTANT_MAX_TOOL_CALL_ITERATIONS` (default `8`) — how many chained tool-call rounds one turn may make. A turn costs up to `1 + this` model calls. On the final permitted round the model is offered no tools, so it answers in text instead of erroring.
- `AI_RESPONSE_TIMEOUT` (default `90`) — covers the **whole turn**. Its clock starts when the reply's job starts. A message whose job never started isn't timed by it: `ChatResumeJob` queues its reply again after a minute, and after ten minutes the chat offers Retry instead (see [Where AI jobs run](#where-ai-jobs-run-sidekiq-lanes)). A worker answers `RAILS_AI_MAX_THREADS` chats at once (one by default), so a chat can wait in the queue for another one's turn.

The assistant only shows text once a response actually contains some — a tool-call-only response produces nothing to display — so a turn that chains several tool calls sits on "Thinking…" through all of them (and with `OPENAI_SUPPORTS_STREAMING=false`, nothing appears until each reply is whole). At the defaults the worst case is nine sequential model calls plus eight tool-round executions.

**Fix:** size `AI_RESPONSE_TIMEOUT` as a **sum**, not simply as a number larger than the per-call limit:

```text
AI_RESPONSE_TIMEOUT ≥ (1 + ASSISTANT_MAX_TOOL_CALL_ITERATIONS) × OPENAI_REQUEST_TIMEOUT
                      + tool execution
```

You have two levers, and the cheaper one is usually the tool-call cap, because it divides the first term. With `ASSISTANT_MAX_TOOL_CALL_ITERATIONS=2` a turn costs at most three model calls instead of nine, cutting the timeout you need by two-thirds. The trade-off is that genuinely long tool chains fail earlier, with a clear "exceeded the tool-call limit" error rather than a timeout.

```bash
OPENAI_REQUEST_TIMEOUT=300
ASSISTANT_MAX_TOOL_CALL_ITERATIONS=2
AI_RESPONSE_TIMEOUT=1200   # (1 + 2) × 300 = 900, plus 300 headroom
```

Keeping the full eight iterations at 300s per call would instead need `9 × 300 = 2700` plus headroom — which is why lowering the cap is usually the better trade.

If `AI_RESPONSE_TIMEOUT` ends up below what the turn actually takes, you get a generic "no response" instead of the specific timeout error, and the job keeps running and burning tokens after the chat has given up.

Under the Settings UI, they're the timeout on the provider's page and the time limit under **Chat replies**, both from **Settings → Server AI**, which take effect without a restart when the corresponding environment variable is not configured. Environment variables win over the settings fields. The minimum accepted chat response timeout is `30`.

Restart `web` and `worker` after changing the environment variables, and make sure your Docker Compose file forwards them into the containers.

### No Provider Available

**Symptom:** "Provider not found" or similar error

**Fix:**
1. Check `OPENAI_ACCESS_TOKEN` is set
2. For custom providers, verify `OPENAI_URI_BASE` and `OPENAI_MODEL`
3. Restart Sure after changing environment variables
4. Check logs for specific error messages

### "Failed to generate response" with External Assistant

**Symptom:** Chat shows "Failed to generate response" when expecting the external assistant

**Check in order:**

1. **Is external routing active?** It's on when the family has turned on **Let &lt;agent&gt; answer chats** in **Settings → AI features**.

2. **Can Sure reach the agent?** Test from inside the worker pod (use `sh -c` so the env var expands inside the pod, not locally):
   ```bash
   kubectl exec deploy/sure-worker -c sidekiq -- \
     sh -c 'curl -s -o /dev/null -w "%{http_code}" \
     -H "Authorization: Bearer $EXTERNAL_ASSISTANT_TOKEN" \
     -H "Content-Type: application/json" \
     -d "{\"model\":\"test\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}" \
     $EXTERNAL_ASSISTANT_URL'
   ```
   - **Exit code 7 (connection refused):** Network policy is blocking. Check egress rules, and remember to use the `targetPort`, not the service port.
   - **HTTP 401/403:** Token mismatch between Sure's `EXTERNAL_ASSISTANT_TOKEN` and the agent's expected token.
   - **HTTP 404:** Wrong URL path. Must be `/v1/chat/completions`.

3. **Check worker logs** for the actual error:
   ```bash
   kubectl logs deploy/sure-worker -c sidekiq --tail=50 | grep -i "external\|assistant\|error"
   ```

4. **If using Pipelock:** Check the Pipelock deployment logs. A crashed Pipelock proxy can block outbound requests:
   ```bash
   kubectl logs deploy/sure-pipelock --tail=20
   ```

### High Costs

**Symptom:** Unexpected bills from cloud provider

**Analysis:**
1. Check Langfuse for usage patterns
2. Look for unusually long conversations
3. Check if you're using an expensive model

**Optimization:**
1. Switch to cheaper model for categorization
2. Consider local LLM for high-volume tasks
3. Implement rate limiting if needed
4. Review and optimize system prompts

## Advanced Topics

### Custom System Prompts

The builtin AI assistant uses a system prompt that defines its behavior. The prompt lives in `app/prompts/chat_system/`. This does not apply to external assistants, which manage their own prompts.

The prompt has two halves: `instructions.txt.erb`, which is byte-identical on
every request (providers cache and discount an exactly-repeated prefix), and
`context.txt.erb`, a trailing `## Session context` block holding everything
volatile (date, currency, account roster, categories). A family override
replaces the instructions and keeps the session context.

**What you can customize:**
- Tone and personality
- Response format
- Rules and constraints
- Domain expertise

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

The built-in prompts live in `app/prompts/`, one folder per variant.

Overriding the chat prompt gives up some prompt caching. The static half is
byte-stable so providers discount the repeated prefix; a family that overrides it
gets its own prefix, which no longer shares a cache entry with other families on
the same API key. The first request after each edit also pays full price. The
result is a small, temporary increase in cost.

Evals always score the default. `Eval::Runners::ChatRunner` renders
`chat_system/instructions` directly, which keeps eval scores reproducible. Editing a
family's prompt does not change them.

Custom OpenAI-compatible endpoints need a little more care. The categorizer and
merchant parsers look for a `{"categorizations": [...]}` or `{"merchants": [...]}`
wrapper key, but Sure also asks for that key in a per-request message your
override does not replace, so rewording or dropping the example JSON is safe on
its own. Parsing breaks when an override *contradicts* the output format:
asking for reasoning before the answer, a different wrapper key, YAML, or tags
around the result. Smaller local models tend to follow the system prompt over
the per-request one. Because of that, the editor still warns when a custom
OpenAI override drops the example JSON: the request-level fallback usually
covers it, but the warning is a precaution for models that don't fall back
that way.

That risk applies to every mode except a strict schema the endpoint honors:
`none` applies no constraint, `json_object` guarantees JSON but not the shape,
and `auto` (the default) tries `strict`, then `json_object`, then `none`, moving
on when the answer doesn't parse or more than half the results come back empty.
Native OpenAI (strict schema) and Anthropic (native structured output) enforce
the shape server-side. In `auto`, bill setup and PDF import ask an
OpenAI-compatible server for `json_object`, then no format if it answers 400,
as they did before; set `LLM_JSON_MODE=strict` to give them the strict schema
too. Any other `LLM_JSON_MODE` applies to every feature.

#### In code (the default every family starts from)

1. Fork the repository
2. Edit `app/prompts/chat_system/instructions.txt.erb` (keep customizations
   there so the prompt stays cacheable; only put genuinely per-request data in
   `context.txt.erb`)
3. Rebuild and deploy

### Function Calling

The assistant uses OpenAI's function calling (tool use) to access user data:

**Available functions:**

Read and analysis:
- `get_transactions` - Search transactions with filters, sorting and pagination
- `get_recurring_transactions` - Detected and manual recurring transactions (subscriptions, bills) with totals
- `get_accounts` - Accounts with ids and current balances; opt-in balance history series
- `get_holdings` - Investment holdings
- `get_balance_sheet` - Net worth, assets and liabilities with a configurable history period and interval
- `get_income_statement` - Income and expenses for a period, with monthly series, prior-period comparison and account filtering
- `get_budget` - Budget summary for a month
- `get_merchants` - Merchants with the ids update_transaction accepts and the exact names get_transactions filters on
- `get_tags` / `get_categories` - Tag and category listings with pagination

Write:
- `update_transaction`, `update_budget`, `create_goal`
- `split_transaction` / `unsplit_transaction` - Split a transaction into parts, re-split it, or undo the split
- `unmatch_transfer` - Unlink a wrongly matched transfer
- `update_transfer` - Count a transfer into an investment account as spending or as a plain transfer
- `create_tag` / `update_tag`, `create_category` / `update_category` / `delete_category`

Documents:
- `import_bank_statement` - Import bank statement data
- `search_family_files` - Search uploaded documents (vector store)

These are defined in `app/models/assistant/function/`. Preview tools
(Statement Vault, `get_valuations`, `get_insights`) are listed in
[mcp.md](mcp.md#preview-tools).

### PDF import

Sure reads an uploaded PDF in one of four ways, then checks what the model returned:

| Way | When | Sent to the provider |
|---|---|---|
| **PDF** | The model reads PDFs natively (Anthropic, OpenAI's own API) and the file is within the provider's inline limit: at most 100 pages, and 32 MiB on OpenAI or 23.25 MiB (24,379,392 bytes) on Anthropic, whose 32 MB request limit must also hold the file's base64 encoding | The PDF file itself |
| **Text** | The PDF has a text layer | The text layer, a batch of pages at a time |
| **Images** | The model reads images (OpenAI's vision models, Anthropic, and any custom OpenAI-compatible server) | Each page as a 150 dpi image at high detail |
| **OCR** | An OCR model is set up (from the next config release; see below) | Each page as an image to the OCR model, then its transcription to the text model |

- **PDF import runs only on a model with PDF support, as before:** OpenAI's vision models,
  Claude, and a custom OpenAI-compatible server unless `OPENAI_SUPPORTS_PDF_PROCESSING=false`,
  which turns PDF import off, text PDFs included.
- **A custom server whose model takes no images needs no setting.** PDFs with a text layer import as
  text. A scan is refused and fails with the reason. Server AI shows the Vision check as not
  supported when it recognizes the refusal (llama.cpp's and Ollama's "image input is not supported"),
  and as failing when the server words it differently. Set `OPENAI_SUPPORTS_PDF_PROCESSING=false`
  only to turn PDF import off.
- **Auto, the default, tries them in that order**, skipping a way the model can't do. A scan
  with no text layer is never sent as empty text. The next statement for the same account and
  model starts from the way that last passed.
- **"Read as"** on the upload form, and on the chat tool, picks one way. A way the model can't do
  is greyed out with the reason. An import can be **read again** another way before anything is
  published.
- **Pages are batched, not capped at five.** Transaction extraction can batch pages across a long
  statement once the document has been classified as a statement, so a long statement costs more
  requests, and a scan costs more image tokens than it did at the old low detail. Classification
  reads at most three batches before giving up, so a document it doesn't recognize as a statement
  may not have every page read.
- **Checks.** Every statement extraction is checked without knowing the answer: the opening
  balance plus every row makes the closing balance (using the balances printed in the text when
  they're found, or those the model reported for an image-only scan). Amount and date checks run
  only when source text is available — a text layer or an OCR transcription — so every amount
  appears in that text and most dates match the date printed next to their amount. When Auto's
  extraction fails, it tries the next way. If none passes, the best one is kept and flagged: the
  import shows which checks failed, and publishing asks for confirmation. The date check is a
  heuristic tuned on two statements.
- **Pages are rendered by `pdftoppm`** (poppler-utils, in the Docker image) in a child process
  with an empty environment, a 30-second timeout, CPU and memory limits, and a page range; a page
  over 25 million pixels is refused. A missing `pdftoppm` shows as such on **Settings → Server AI**.
- **OpenAI-compatible servers never get the PDF file itself**: llama.cpp and Gemini's compatible
  API refuse it, and OpenRouter charges to parse it.

**OCR.** OCR models (a local model such as Unlimited-OCR-2 on llama.cpp, read through chat with
its own prompt, or Mistral and Cohere's OCR services) are supported in the code, but there is no
setting for them yet: they become configurable with the AI settings tables. Until then "Read as:
OCR" is greyed out, and a scan is read as images on a vision model. Cohere's OCR (`parse-v5.0`,
one page image per request) has been tested live; Mistral's hasn't. A llama.cpp OCR model needs
`--special` so its table tags reach Sure.

### Vector Store (Document Search)

**Since the AI plumbing's documents release:**

- When the backend asks Sure to embed, embeddings go through the same HTTP stack as every other
  AI call (proxy, retries, usage rows on the usage page under `embed` and `search_documents`).
  That's pgvector, whose column size comes from `EMBEDDING_DIMENSIONS`, as before. OpenAI's own
  vector store embeds the files and the query on its side, so don't expect a `search_documents`
  embedding usage row from that backend.
- Searches drop matches scoring under 0.3, the default threshold, on OpenAI's vector store and
  on pgvector. It's a score cutoff, not a guarantee: in the example measured on OpenAI's store it
  removed the other statements a question about one statement used to get as context, but a
  passage from another document can still score above it. **The threshold is calibrated on OpenAI's store** (a relevant hit scored 0.84, wrong ones
  0.14–0.17). pgvector's scores depend on the embedding model: in testing, unrelated text scored
  0.47 on Gemini's `gemini-embedding-001` and 0.77 on `granite-embedding-small-english-r2`, so
  0.3 rarely filters there. **The threshold is a setting per embedding model**, on **Settings →
  Documents**, for both stores, with 0.3 as the default.
- **Each vector size has its own chunks table** (`vector_store_chunks_1024`, say), so a model of
  another size starts a new table rather than failing; the upgrade renames the existing
  `vector_store_chunks` by its size. Sure doesn't ask the model for a size (some models refuse
  it). Documents indexed with the earlier model stay, unsearched, until each household re-indexes
  or deletes them.
- **A custom OpenAI-compatible server (`OPENAI_URI_BASE` with a token) no longer gets OpenAI's
  vector store by default.** If your proxy serves OpenAI's Files and Vector Stores APIs and you use
  document search through it, set `VECTOR_STORE_PROVIDER=openai` when you upgrade. Without it,
  uploads aren't indexed, searches find nothing, and deleting a family can't delete its store.
- **OpenAI vector store:** documents show *processing* until OpenAI has indexed them, and
  *unreadable* when the index is empty (a scan: OpenAI's file search reads text layers only).
  Removing a document deletes its file from OpenAI's Files API; if that fails, the local row and
  the store attachment are kept, so retrying the removal can find and delete the file. Deleting a
  family removes its store on a best-effort basis: the adapter keeps the store and its attachments
  when any file deletion fails, but the family's store id is gone, so there is no later retry.
  **Files left behind by a family deletion, or documents removed before this release, can't be
  traced to a row and stay in your OpenAI account**: check the cleanup warnings, then list them in
  OpenAI's dashboard (Storage → Files, purpose `assistants`). Delete only files you can confirm
  nothing uses any more: an unfamiliar name doesn't make a file an orphan, as it may belong to a
  current Sure document or another app. When you can't tell, leave it.
- New statements uploaded directly to the vault are indexed for search only if the uploader's AI
  switch is on (checked again when the indexing job runs). Indexing triggered by an explicit PDF
  import doesn't depend on that switch, and jobs queued before this check was added have no
  uploader to recheck.


Sure's AI assistant can search documents that have been uploaded to a family's vault. Under the hood, documents are indexed in a **vector store** so the assistant can retrieve relevant passages when answering questions (Retrieval-Augmented Generation).

#### How It Works

1. When a user uploads a document to their family vault, it is automatically pushed to the configured vector store.
2. When the assistant needs financial context from uploaded files, it calls the `search_family_files` function.
3. The vector store returns the most relevant passages, which the assistant uses to answer the question.

#### Supported Backends

| Backend | Status | Best For | Requirements |
|---------|--------|----------|--------------|
| **OpenAI** (default) | ready | Cloud deployments, zero setup | `OPENAI_ACCESS_TOKEN` |
| **Pgvector** | ready | Self-hosted, full data privacy | PostgreSQL with `pgvector` extension + embedding model |
| **Qdrant** | scaffolded | Self-hosted, dedicated vector DB | Running Qdrant instance |

#### Configuration

##### OpenAI (Default)

No extra configuration is needed. If you already have `OPENAI_ACCESS_TOKEN` set for the AI assistant, document search works automatically. OpenAI manages chunking, embedding, and retrieval. With a custom `OPENAI_URI_BASE`, set `VECTOR_STORE_PROVIDER=openai` too, and only if that server serves OpenAI's Files and Vector Stores APIs.

```bash
# Already set for AI chat - document search uses the same token
OPENAI_ACCESS_TOKEN=sk-proj-...
```

##### Pgvector (Self-Hosted)

Use PostgreSQL's pgvector extension for fully local document search. All data stays on your infrastructure.

**Requirements:**
- Use the `pgvector/pgvector:pg18-trixie` Docker image instead of `postgres:18` (drop-in replacement: both are PostgreSQL 18 images and share the `/var/lib/postgresql` volume layout; to move an existing PostgreSQL 16 database, see [PostgreSQL major version upgrades](docker.md#postgresql-major-version-upgrades))
- An embedding model served via an OpenAI-compatible `/v1/embeddings` endpoint (e.g. Ollama with `mxbai-embed-large`)
- Sure creates a chunks table for the embedding model's vector size (`vector_store_chunks_<size>`) when it first indexes a document

```bash
# Required
VECTOR_STORE_PROVIDER=pgvector

# Embedding model configuration
EMBEDDING_MODEL=mxbai-embed-large         # Default: mxbai-embed-large
EMBEDDING_DIMENSIONS=1024                 # Default: 1024 (must match your model)
EMBEDDING_URI_BASE=http://ollama:11434/v1 # Falls back to OPENAI_URI_BASE if not set
EMBEDDING_ACCESS_TOKEN=                   # Falls back to OPENAI_ACCESS_TOKEN
```

These variables apply when the deprecated environment variables configure AI. Under the
Settings UI, choose the embedding model on **Settings → Documents** instead; under `AI_CONFIG`,
in the file's `embed` route. A separate `EMBEDDING_URI_BASE` that needs a key needs
`EMBEDDING_ACCESS_TOKEN`; an inherited OpenAI URL without a version, such as
`https://gateway.example`, gets `/v1` as it does for chat.

Sure enables the `vector` extension when it first provisions the chunks table,
provided the database user has permission. If **Settings → Documents** says that
the extension is available but not enabled and automatic provisioning cannot
enable it, connect as the PostgreSQL superuser and run:

```sql
CREATE EXTENSION vector;
```

The LLM and embedding endpoints are independent. A common fully local setup is
an OpenAI-compatible chat model through `OPENAI_URI_BASE`, pgvector for storage,
and an embedding model through `EMBEDDING_URI_BASE`. Make sure
`EMBEDDING_DIMENSIONS` matches the selected embedding model (for example,
`mxbai-embed-large` uses 1024 dimensions).

If you are using Ollama (as in `compose.example.ai.yml`), pull the embedding model:

```bash
docker compose -f compose.example.ai.yml --profile local-ai up -d --wait ollama
docker compose exec ollama ollama pull mxbai-embed-large
```

> [!NOTE]
> Changing `EMBEDDING_MODEL`, or the model on **Settings → Documents**, deletes nothing.
> Vectors from different models aren't comparable, so Sure starts a new store for each household
> (and a new chunks table for a new vector size). Documents indexed with the earlier model aren't
> searched until each household's admin re-indexes or deletes them on **Settings → Documents**.
> A document can be re-indexed only while its file is kept.

##### Qdrant (Self-Hosted)

> [!CAUTION]
> Qdrant is not implemented yet. Use OpenAI or pgvector for document search.

Use a dedicated Qdrant vector database:

```bash
VECTOR_STORE_PROVIDER=qdrant
QDRANT_URL=http://localhost:6333   # Default if not set
QDRANT_API_KEY=your-api-key        # Optional, for authenticated instances
```

Docker Compose example:

```yaml
services:
  sure:
    environment:
      - VECTOR_STORE_PROVIDER=qdrant
      - QDRANT_URL=http://qdrant:6333
    depends_on:
      - qdrant

  qdrant:
    image: qdrant/qdrant:latest
    ports:
      - "6333:6333"
    volumes:
      - qdrant_data:/qdrant/storage

volumes:
  qdrant_data:
```

> **Note:** The Qdrant adapter is currently a skeleton. A future release will add full support including collection management and embedding configuration.

#### Verifying the Configuration

Each AI setting shows whether it works, beside the control that changes it. Opening a page calls no
model: it shows what the workers last found.

- **Settings → Server AI** lists each provider's last checks and what's wrong with it, and says how many
  things need attention. A provider's own page shows the same.
- **Settings → Documents** has the document store's check, with its embedding model's.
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
asked for its list of models, never sent a chat. Streaming, reasoning and confidence are shown as
declared only. A model checked less than a minute ago isn't checked again. Results are kept for 24
hours in Sidekiq's Redis, with their age. They appear on an open page as they arrive when Action Cable
uses Redis; in development, reload it yourself.

A model that can't be reached is also skipped by real calls for a minute, so its features move to the
next model on their route. Failed checks are written to **Settings → Debug logs** and to the log, with
addresses redacted and without credentials.

With the `llama_cpp` and `ollama` presets, a check also reads the context window the server runs the
model with, and warns when the model is set to a larger one. Ollama reports a loaded model's own
window, else the most the model can take.

#### When a Feature Stops Working

Each row of **Settings → AI features** says when its feature can't run, and why. Family admins also
see a banner on every page when a feature that worked has stopped: every model it could use is down, a
spending limit is reached, or it now sends more than the household agreed to. Dismissing the banner
hides those problems until the next sign-in.

#### Workers with Different Settings

Each AI worker publishes which AI configuration it loaded when it started. System health warns, and names
the workers, when they loaded different ones: give them all the same `AI_CONFIG` file, or the same
variables, and restart them. It also warns when more than one AI worker runs with **Answer chat first**
on and a local model host, because each worker counts that host's requests on its own.

Changes made on the AI settings pages reach every process without a restart. The config file and
environment variables are read when a container starts, so restart **both** `web` and `worker`.

#### Troubleshooting Pgvector and Embeddings

**Settings → Documents** shows the PostgreSQL check and the embedding model's, under **For this server**.

If PostgreSQL reports that the `vector` extension is not enabled, make sure the
database image includes pgvector, then enable the extension as a database owner
or superuser:

```bash
sudo -u postgres psql -d sure_production -c "CREATE EXTENSION IF NOT EXISTS vector;"
```

If no `vector_store_chunks_<size>` table exists yet, Sure creates one when it first indexes a
document. If an older install has none, confirm the migration state and re-run the conditional
vector-store migration with the pgvector provider selected:

```bash
RAILS_ENV=production bundle exec rails db:migrate:status
VECTOR_STORE_PROVIDER=pgvector RAILS_ENV=production bundle exec rails db:migrate:redo VERSION=<migration_version>
```

If embedding calls fail because the vectors have another size than the model is set to, align
`EMBEDDING_MODEL` and `EMBEDDING_DIMENSIONS` with the embedding provider's
documented vector size. For example, `gemini-embedding-2-preview` returns 3072
dimensions by default, so a matching configuration is:

```bash
EMBEDDING_MODEL=gemini-embedding-2-preview
EMBEDDING_DIMENSIONS=3072
```

Changing the embedding model, or its size, reshapes nothing: a model of another size gets its
own chunks table. Documents indexed with the earlier model aren't searched until each household
re-indexes or deletes them on **Settings → Documents**. A chunks table that no
household uses any more can be dropped once its documents are re-indexed or deleted.

Restart Sure after changing environment values so the new settings are present
in both web and worker processes. If the embedding check times out, raise the embedding
endpoint's timeout, which its check and real calls share.

You can also check the adapter from the Rails console:

```ruby
VectorStore.configured?          # => true / false
VectorStore.adapter              # => #<VectorStore::Openai:...>
VectorStore.adapter.class.name   # => "VectorStore::Openai"
```

#### Supported File Types

The following file extensions are supported for document upload and search:

`.pdf`, `.txt`, `.md`, `.csv`, `.json`, `.xml`, `.html`, `.css`, `.js`, `.rb`, `.py`, `.docx`, `.pptx`, `.xlsx`, `.yaml`, `.yml`, `.log`, `.sh`

#### Privacy Notes

- **OpenAI backend:** Document content is sent to OpenAI's API for indexing and search. The same privacy considerations as the AI chat apply.
- **Pgvector backend:** Stored chunks stay in PostgreSQL. Text is still sent to the configured embedding endpoint, which may be local or remote.
- **Qdrant backend:** The adapter is currently scaffolded and cannot upload or search documents.

### Multi-Model Setup

Currently not supported out of the box, but you could:
1. Create multiple provider instances
2. Add routing logic to select provider based on task
3. Update controllers to specify which provider to use

### Rate Limiting

To prevent abuse or runaway costs:

1. Use [Rack::Attack](https://github.com/rack/rack-attack) (already included)
2. Configure in `config/initializers/rack_attack.rb`
3. Limit requests per user or globally

Example:
```ruby
# Limit chat creation to 10 per minute per user
throttle('chats/create', limit: 10, period: 1.minute) do |req|
  req.session[:user_id] if req.path == '/chats' && req.post?
end
```

## External chat assistant

The External assistant delegates chat to a remote OpenAI-compatible agent gateway. It is separate from the Builtin LLM provider described above.

Add it on **Settings → Server AI** (see [External AI Assistant](#external-ai-assistant)), or with:

```bash
EXTERNAL_ASSISTANT_URL=https://your-agent-host/v1/chat/completions
EXTERNAL_ASSISTANT_TOKEN=your-gateway-token # pipelock:ignore
EXTERNAL_ASSISTANT_MODEL=openclaw/main
```

Configuration behavior:

- `EXTERNAL_ASSISTANT_URL` is the full chat-completions endpoint. Sure sends requests to this URL verbatim; it does not append `/v1/chat/completions`.
- On **Settings → Server AI**, Sure asks the agent for its `/v1/models` once the address and key are saved, and lists what it returns to choose from. You can also type the name.
- The selected value is sent as the OpenAI-compatible `model` routing value, such as `openclaw/main`. This selects an external agent. It does not select or change the LLM configured behind that agent.
- The gateway must return standard streaming chat-completion events (`choices[0].delta.content`) followed by `data: [DONE]`.
- An authentication, endpoint, or agent-selection failure comes from the external gateway. Check the gateway's response and logs when Sure reports an HTTP error.

Upgrading: deployments that set only the URL and token keep working. When no agent is selected, Sure uses `openclaw/main`, which matches the previous implicit `main` agent. `EXTERNAL_ASSISTANT_AGENT_ID` is still read for existing deployments and maps to `openclaw/<id>` until an agent is selected. Once a model is selected in Settings or with `EXTERNAL_ASSISTANT_MODEL`, the agent routing header always follows that model. New configurations should use `EXTERNAL_ASSISTANT_MODEL`.

## Resources

- [OpenAI Documentation](https://platform.openai.com/docs)
- [Ollama Documentation](https://github.com/ollama/ollama)
- [OpenRouter Documentation](https://openrouter.ai/docs)
- [Langfuse Documentation](https://langfuse.com/docs)
- [Sure GitHub Repository](https://github.com/we-promise/sure)

## Support

For issues with AI features:
1. Check this documentation first
2. Search [existing GitHub issues](https://github.com/we-promise/sure/issues)
3. Open a new issue with:
   - Your configuration (redact API keys!)
   - Error messages
   - Steps to reproduce
   - Expected vs. actual behavior

---

**Last Updated:** September 2026
