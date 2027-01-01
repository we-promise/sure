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

The interactive chat where users ask questions about their finances. Routes through one of two backends, or is turned off:

- **Builtin** (default): Uses the LLM provider selected by `LLM_PROVIDER`: the OpenAI-compatible provider (`OPENAI_ACCESS_TOKEN` / `OPENAI_URI_BASE` / `OPENAI_MODEL`, the default) or the [native Anthropic provider](#anthropic-native). Calls Sure's function tools directly (get_accounts, get_transactions, etc.).
- **External**: Delegates the entire conversation to a remote AI agent. The agent calls back to Sure via MCP to access financial data. Set `ASSISTANT_TYPE=external` as a global override, or configure each family's assistant type in Settings.
- **None in app** (`mcp_only`): Removes the in-app chat for the household: the right-hand chat sidebar and its toggle, the mobile Assistant tab, and the buttons that start a chat. Bring your own agent and connect it through [MCP](mcp.md), which keeps working. Set `ASSISTANT_TYPE=mcp_only` to remove the chat for every family.

### 2. Auto-Categorization and Merchant Detection (background)

Background jobs that classify transactions and detect merchants. These use the LLM provider selected by `LLM_PROVIDER` (OpenAI-compatible or native Anthropic; categorization uses [Jev](#jev-typesafe-for-categorization) instead when the instance chooses it), regardless of what the chat assistant uses. They rely on structured output with JSON schemas, not conversational chat.

### What this means in practice

| Setting | Chat assistant | Auto-categorization |
|---------|---------------|---------------------|
| `ASSISTANT_TYPE=builtin` (default) | Uses the LLM provider | Uses the LLM provider |
| `ASSISTANT_TYPE=external` | Uses external agent | Still uses the LLM provider |
| `ASSISTANT_TYPE=mcp_only` | None in app; connect your own agent via MCP | Unchanged; uses the configured categorization provider |

If you use an external agent for chat, you still need an LLM provider configured (`OPENAI_ACCESS_TOKEN` or `ANTHROPIC_API_KEY`) for auto-categorization and merchant detection to work. The two systems are fully independent.

With `mcp_only`, the buttons that start a chat go too, including the bills AI review. Smart fill and smart configuration don't start a chat, so they follow each member's own AI switch, like the other AI features. Insights never use AI: their text comes from templates.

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
- **Prompt and background work take turns.** The `ai` capsule picks between `ai_prompt` and `ai_background` at random on each fetch, as PDF import and categorization shared one queue before, so a long PDF backlog can't stop categorization. For a household running a local model on its own hardware, **Settings → Self-hosting → Local model, one household** (or `AI_LOCAL_CHAT_FIRST=true`) runs waiting PDF imports and document indexing before background work instead; background work then waits while any prompt work is queued. Neither interrupts the AI job already running. Auto-categorization, merchant-detection and merchant-enhancement jobs run one batch each, of at most `LLM_MAX_ITEMS_PER_CALL` items (default `25`), fewer if the batch doesn't fit the context window, and enqueue the rest at the back of the queue, so a large run takes turns with other families' work; PDF import and chat jobs can make several calls. With one AI thread, a PDF import waits behind the AI job already running.
- **Visible waiting:** a chat that waits for another interactive request at its local model host says "Waiting in line ..." in its bubble. A chat still in the queue, or waiting for its model host, isn't given up on. `AI_RESPONSE_TIMEOUT` counts from when its job starts.
- **Chat reservation:** with **Local model, one household** turned on, while you click into or type in the chat box, and chat's model is local, that host starts no new PDF or background AI request for 60 seconds, so your message reaches the model next. PDF requests wait, and background jobs come back later; a request that is already running isn't interrupted until you send the message, which also ends the hold. Back-to-back holds stop after 15 minutes and resume 60 seconds later, so background AI work gets a turn. While work is put off, a bubble above the chat box shows the countdown, or says one is still finishing. A cloud model holds nothing. With an external assistant, whose own models may be on any of your local model hosts, typing and the assistant's whole answer hold new background requests off all of them; PDF requests still start, and a request or a local Jev batch already running finishes first. With the setting off, nothing is held.
- **One AI thread suits a model that serves one request at a time,** such as a local model on CPU: background calls then run back to back, keeping the model's prompt cache warm. If your provider serves requests in parallel (hosted APIs, or a local server with several slots), raise `RAILS_AI_MAX_THREADS`, and `RAILS_MAX_THREADS` by the same amount so the default capsule keeps its threads. It also sets how many chats the worker answers at once, external assistant chats included. An agent that answers one chat at a time, such as OpenClaw on one local model, gains nothing from more: the next chat only waits in the agent instead of in the queue, with its time already running.
- **The worker must load `config/sidekiq.yml`,** as `bundle exec sidekiq` does by default. A worker started with its own queue list (`sidekiq -q …`, a custom Helm `worker.command`) doesn't get the AI capsules. If no worker polls `ai_interactive`, `ai_prompt` and `ai_background`, **System health** (`/admin/system_health`) and the site-wide banner report "No worker is processing the AI queues", and the chat page warns that responses may not be delivered. Keep `-C config/sidekiq.yml`; adding `-q ai_interactive -q ai_prompt -q ai_background` also works, but AI jobs then share that worker's threads, and chat has no threads of its own.
- **System health:** AI backlog doesn't count towards "queue backed up" (a large merchant-detection run can queue for hours), but "Oldest job age" still includes it. Check the queue table or `/sidekiq` to see which queue is waiting.
- **Upgrading:** AI jobs moved from `ai_high_priority` and `ai_low_priority` to the three lane queues, and chat got the `ai_chat` capsule. The `ai` capsule still drains the old two queues for one release, so jobs already queued there run once (`ai_low_priority`'s in the prompt lane, so they wait for a local model host rather than being put back); while they hold jobs, System health also reports a worker that doesn't poll them. A custom `sidekiq.yml` needs the new queues and the `ai_chat` capsule (copy the shipped one): a worker started with the old file leaves chats unanswered, and System health reports "No worker is processing the AI queues". Each worker running the AI capsules has `RAILS_AI_MAX_THREADS` more threads, for chat.
- **Upgrading from before the AI queues:** AI jobs moved from `high_priority` (chat), `medium_priority` and `scheduled` to the AI queues. Chat jobs already queued under the old queue names still run once, in the default capsule; the background AI jobs changed class too, and their old classes still run them for one release (see below).
- **Large batches:** Sure doesn't limit `LLM_MAX_ITEMS_PER_CALL`. A batch is cut to fit the context window (`LLM_CONTEXT_WINDOW` minus the reply limit and the prompt itself), and a batch that still overflows, or whose answer stops at the reply limit, is halved and sent again. On OpenAI's own API and on Anthropic the window counts only when `LLM_CONTEXT_WINDOW` is set, so their batches are capped by `LLM_MAX_ITEMS_PER_CALL` alone; raise `ANTHROPIC_MAX_TOKENS` (default `4096`) with the batch size so fewer answers get cut.
- **Upgrading:** every background AI feature now runs as `Ai::GenerationJob`. The old job classes (`AutoCategorizeJob`, `AutoDetectMerchantsJob`, `EnhanceProviderMerchantsJob`, and `WorkerAiHealthCheckJob` for the worker check) stay for one release, so a job already queued under one, in whichever queue and including its retries, still runs and hands its work to the new job, and a rule run waiting on it still finishes. They're removed in the next release, so upgrade through this one rather than skipping it.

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

Or in the UI: **Settings** → **Self-Hosting** → **AI Provider** → **Anthropic (Claude)**, then API Key, Base URL and Default Model. An env var disables its field; `LLM_PROVIDER` locks the provider choice.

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
  - **OpenAI-compatible:** it is also the budget, with `LLM_MAX_RESPONSE_TOKENS`, for sizing auto-categorization, merchant and bill batches, and for trimming chat history on Chat Completions endpoints (`LLM_MAX_HISTORY_TOKENS`). The native OpenAI Responses API keeps history on OpenAI's side, so nothing is trimmed there.
  - **Native Anthropic:** background batches are sized to the window only when `LLM_CONTEXT_WINDOW` is set by env or in the settings; the 2048 default doesn't apply, so batches keep their `LLM_MAX_ITEMS_PER_CALL` items. Chat history is sent whole. Set `LLM_CONTEXT_WINDOW` by env (e.g. `200000`) so the prompt lists accounts and categories; its UI field is in the OpenAI panel.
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
CATEGORIZATION_PROVIDER=jev                            # or choose it on the Self-Hosting page
```

- **One choice for the instance.** Since v0.7.7 the Jev choice applies to every family on the instance (it was per family before). On upgrade, an instance with one family keeps that family's choice; on an instance with several, every family goes back to the LLM provider until an admin chooses Jev again. Per-feature model lists come with the AI settings pages in a later release.
- **Endpoints.** TypeSafe-style endpoints ending in `/v1/systemone` work, including a self-hosted server; Jev through OpenRouter (`https://openrouter.ai/api/alpha/decisions`) works with your OpenRouter key as `JEV_API_KEY` and `JEV_MODEL=~typesafe/jev-latest` (or a version, such as `typesafe/jev-1.14`). OpenRouter's free decisions model is `parallel/decisions-fast:free`, used in the live tests for that route. Other hosted servers that speak the same `/v1/systemone` protocol work the same way, with their own key as `JEV_API_KEY`; for example Decision Models: `JEV_ENDPOINT=https://api.decisionmodels.io/v1/systemone` and `JEV_MODEL=s1-pro` (model list: https://decisionmodels.io/models). Anything else isn't supported: Sure leaves an unsupported endpoint out, logs a warning and categorizes with the LLM provider, and the settings form refuses one.
- **Self-hosted servers.** An `http://` endpoint is treated as a server on your own network, on any host (not only localhost). Sure sends it one request at a time; set `JEV_CONCURRENCY` to send more.
- **Confidence threshold.** Only answers from TypeSafe's Jev are held back by the threshold, since only its confidence has been checked: on its own API (`api.typesafe.ai`), or a model whose name contains `typesafe` elsewhere. Other decision models' answers, and a self-hosted server's, always apply.
- **No failover.** When Jev is chosen and fails, the batch is never sent to the LLM provider instead. A timeout, rate limit or outage is retried later; a rejected key or spent credit ends the run, so start it again once the key or credit is fixed.
- **At most 254 categories.** Jev picks from a list of at most 255 options, one of them "no category", so a family with more categories can't be categorized with Jev: its runs fail and say so.
- **Concurrency and timeout.** Jev answers one transaction per request, so a batch runs as parallel requests: 8 at a time on TypeSafe's API (`JEV_CONCURRENCY`), each with `JEV_REQUEST_TIMEOUT` seconds (default 30).
- **Usage.** Each Jev request is a row on the LLM Usage page, grouped per batch.
- **Shadow comparison.** With a shadow rate above 0, a sample of categorization batches also runs on the provider you didn't choose, as a separate background job, and the Self-Hosting page shows how often the two agree. Its answers are never applied.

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
- User headers merge over the client's managed headers — setting `Authorization` here would override the access token.
- Unset, blank, malformed, or non-object JSON is ignored with an error in the logs; chat keeps working. The raw value is never logged.
- Static headers are sent on OpenAI vector-store calls and on configured OpenAI health probes (model list, chat and tool checks), which use the same client builder. The chat and tool checks also send the session header, filled with the call's own id; the model list check doesn't. Embedding calls and native OCR still refuse a static-header endpoint: RubyLLM can't send headers there. A gateway that requires the header only on embeddings is not supported.
- ENV-only: there is no settings-page equivalent. The value is re-read every time a provider client is built (nothing is cached), but updating the environment requires restarting the app.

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
# Responses from custom providers are not streamed and tool-call rounds display
# nothing, so this covers every call the turn makes, not just the first token.
# Size it as a sum:
#   (1 + ASSISTANT_MAX_TOOL_CALL_ITERATIONS) * OPENAI_REQUEST_TIMEOUT
#     + tool execution
# Here (1 + 2) * 180 = 540s of model time, plus headroom, so 720.
AI_RESPONSE_TIMEOUT=720

# Optional: enable debug logging in the AI chat
AI_DEBUG_MODE=true 
```

**Important:** When using Ollama or any custom provider:
- You **must** set `OPENAI_MODEL` - the system cannot default to `gpt-4.1` as that model won't exist in Ollama
- The `OPENAI_ACCESS_TOKEN` can be any non-empty value (Ollama ignores it)
- If you don't set a model, chats will fail with a validation error
- Auto-categorization uses a conservative default `LLM_CONTEXT_WINDOW=2048`, so large category lists or schemas can exhaust the prompt budget before any transactions are sent
- Ollama caps each model's context at **4096 tokens by default** and truncates longer requests silently. Sure sends the assistant's tool definitions with every request, so a small context can cut off tool results mid-turn and the assistant then answers that it has no financial data even though `get_accounts` runs fine. Set the context to at least `LLM_CONTEXT_WINDOW` plus headroom for tool definitions, tool results, and the reply. Sure talks to Ollama's OpenAI-compatible endpoint, which cannot set `num_ctx` per request — bake the limit into the model with a Modelfile (`PARAMETER num_ctx 16384`, then `ollama create` a model from it and point `OPENAI_MODEL` at that model) or set the server-wide default by starting `ollama serve` with `OLLAMA_CONTEXT_LENGTH=16384` — and raise the two together if long chats or large batches come back truncated
- If requests start timing out after raising `LLM_CONTEXT_WINDOW`, increase `OPENAI_REQUEST_TIMEOUT` too; these are separate limits. You can also set this in **Settings → Self-Hosting → OpenAI → Request Timeout** when the environment variable is not configured.
- Responses from custom providers are **not streamed** — the chat shows "Thinking…" until the entire reply is generated, and a turn that chains tool calls stays there through every round, since tool-call responses have no text to display. If the chat errors while your model is clearly still working, raise `AI_RESPONSE_TIMEOUT` or lower `ASSISTANT_MAX_TOOL_CALL_ITERATIONS`; `OPENAI_REQUEST_TIMEOUT` alone will not help. `AI_RESPONSE_TIMEOUT` has to cover the whole turn, so size it as `(1 + ASSISTANT_MAX_TOOL_CALL_ITERATIONS) × OPENAI_REQUEST_TIMEOUT` plus tool execution — a sum, not simply a larger number than the per-call limit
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
      - AI_DEBUG_MODE=true # Optional: enable debug logging in the AI chat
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

For self-hosted deployments, you can configure AI settings through the web interface:

1. Go to **Settings** → **Self-Hosting**
2. Scroll to the **AI Provider** section and choose **OpenAI** or **Anthropic (Claude)**
3. Configure the provider (OpenAI fields shown; for Anthropic see [Anthropic (native)](#anthropic-native)):
   - **Access Token** - Your API key
   - **API Base URL** - Custom endpoint (leave blank for OpenAI)
   - **Model** - Model name (required for custom endpoints)
   - **JSON Mode** - Structured-output format; `Auto` suits most models
4. Optionally set **Max Items Per Batch** under the provider choice; it applies to every provider. For OpenAI-compatible endpoints, also tune **Token Budget** — Context Window and Max Response Tokens. The defaults are conservative so small-context local models work out of the box; raise them for cloud or large-context models.
5. Optionally set **Chat Response Timeout** — how long the chat waits for a whole turn before showing a "no response" error (default 90s). Raise it for slow local models; see [Chat Errors While the Model Is Still Generating](#chat-errors-while-the-model-is-still-generating).

**Note:** Environment variables take precedence over UI settings. When an env var is set, the corresponding UI field is disabled.

**Give the `web` and `worker` containers the same AI variables.** Each process reads its own
environment: the web container decides which AI buttons and actions are offered, and the worker
runs the AI jobs. When their AI variables differ, a feature can be offered that the worker can't
run, or hidden although it would work. Settings saved in the UI are shared by both.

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
> **Set `ASSISTANT_TYPE=external` to route all users to the external agent.** Without it, routing falls back to each family's `assistant_type` DB column (configurable per-family in the Settings UI), then defaults to `"builtin"`. If you want a global override that applies to every family regardless of their UI setting, set the env var. If you only want specific families to use the external agent, skip the env var and configure it per-family in Settings.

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
1. Go to **Settings** -> **Self-Hosting**
2. Set **Assistant type** to "External (remote agent)"
3. Enter the **Endpoint URL** and **API Token** from your agent provider
4. Optionally set an **Agent ID** if the provider hosts multiple agents

**Environment variables:**
```bash
ASSISTANT_TYPE=external                          # Global override (or set per-family in UI)
EXTERNAL_ASSISTANT_URL=https://your-agent/v1/chat/completions
EXTERNAL_ASSISTANT_TOKEN=your-api-token
EXTERNAL_ASSISTANT_AGENT_ID=main                 # Optional, defaults to "main"
EXTERNAL_ASSISTANT_SESSION_KEY=agent:main:main   # Optional, for session persistence
EXTERNAL_ASSISTANT_ALLOWED_EMAILS=user@example.com  # Optional, comma-separated allowlist
```

When environment variables are set, the corresponding UI fields are disabled (env takes precedence).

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
ASSISTANT_TYPE=external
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
  ASSISTANT_TYPE: external
  EXTERNAL_ASSISTANT_URL: https://your-agent/v1/chat/completions
  EXTERNAL_ASSISTANT_TOKEN: your-api-token
  MCP_API_TOKEN: your-mcp-token          # For agent callback
  MCP_USER_EMAIL: user@example.com        # User the agent acts as
```

Or configure the assistant via the Settings UI after startup (MCP env vars are still required for callback).

## Assistant Architecture

Sure's AI assistant system uses a modular architecture that allows different assistant implementations to be plugged in based on configuration. This section explains the architecture for contributors who want to understand or extend the system.

### Overview

The assistant system evolved from a monolithic class to a module-based architecture with a registry pattern. This allows Sure to support multiple assistant types (builtin, external) and makes it easy to add new implementations.

**Key benefits:**
- **Extensible:** Add new assistant types without modifying existing code
- **Configurable:** Choose assistant type per family or globally
- **Isolated:** Each implementation has its own logic and dependencies
- **Testable:** Implementations are independent and can be tested separately

### Component Hierarchy

#### `Assistant` Module

The main entry point for all assistant operations. Located in `app/models/assistant.rb`.

**Key methods:**

| Method | Description |
|--------|-------------|
| `.for_chat(chat)` | Returns the appropriate assistant instance for a chat |
| `.config_for(chat)` | Returns configuration for builtin assistants |
| `.available_types` | Lists all registered assistant types |
| `.function_classes` | Returns all available function/tool classes |

**Example usage:**

```ruby
# Get an assistant for a chat
assistant = Assistant.for_chat(chat)

# Respond to a message
assistant.respond_to(message)
```

#### `Assistant::Base`

Abstract base class that all assistant implementations inherit from. Located in `app/models/assistant/base.rb`.

**Contract:**
- Must implement `respond_to(message)` instance method
- Includes `Assistant::Broadcastable` for real-time updates
- Receives the `chat` object in the initializer

**Example implementation:**

```ruby
class Assistant::MyCustom < Assistant::Base
  def respond_to(message)
    # Your custom logic here
    assistant_message = AssistantMessage.new(chat: chat, content: "Response")
    assistant_message.save!
  end
end
```

#### `Assistant::Builtin`

The default implementation that uses the configured OpenAI-compatible LLM provider. Located in `app/models/assistant/builtin.rb`.

**Features:**
- Uses `Assistant::Provided` for LLM provider selection
- Uses `Assistant::Configurable` for system prompts and function configuration
- Supports function calling via `Assistant::FunctionToolCaller`
- Streams responses in real-time

**Key methods:**

| Method | Description |
|--------|-------------|
| `.for_chat(chat)` | Creates a new builtin assistant with config |
| `#respond_to(message)` | Processes a message using the LLM |

#### `Assistant::External`

Implementation for delegating chat to a remote AI agent. Located in `app/models/assistant/external.rb`.

**Features:**
- Sends conversation to external agent via OpenAI-compatible API
- Agent calls back to Sure's `/mcp` endpoint for financial data
- Supports access control via email allowlist
- Streams responses from the agent

**Configuration:**

```ruby
config = Assistant::External.config
# => #<struct url="...", token="...", agent_id="...", session_key="...">
```

### Registry Pattern

The `Assistant` module uses a registry to map type names to implementation classes:

```ruby
REGISTRY = {
  "builtin" => Assistant::Builtin,
  "external" => Assistant::External
}.freeze
```

**Type selection logic:**

1. Check `ENV["ASSISTANT_TYPE"]` (global override)
2. Check `chat.user.family.assistant_type` (per-family setting)
3. Default to `"builtin"`

**Example:**

```ruby
# Global override
ENV["ASSISTANT_TYPE"] = "external"
Assistant.for_chat(chat) # => Assistant::External instance

# Per-family setting
family.update(assistant_type: "external")
Assistant.for_chat(chat) # => Assistant::External instance

# Default
Assistant.for_chat(chat) # => Assistant::Builtin instance
```

### Function Registry

`Assistant.function_classes(user = nil)` centralizes all available financial
tools. The full list lives in `app/models/assistant.rb` (not repeated here;
it drifts). Passing a user matters: preview tools
(`PREVIEW_FUNCTION_CLASSES`) are appended only when that user has preview
features enabled.

These functions are:
- Used by builtin assistants for LLM function calling
- Exposed via the MCP endpoint for external agents
- Defined in `app/models/assistant/function/`

### Responder loop

`Assistant::Responder` drives the tool loop. Facts that matter when adding a
function:

- The iteration cap counts **rounds** (model round-trips), not individual
  calls; parallel calls in one round count once. Default 8, override with
  `ASSISTANT_MAX_TOOL_CALL_ITERATIONS`.
- On the final permitted round the follow-up request offers **no tools**, so
  the model must answer in text with whatever it gathered (a grace turn
  instead of a dead chat). `ToolCallLimitError` remains as a backstop.
- Tool failures do not raise out of the loop. `FunctionToolCaller` returns
  `{error:, hint:}` results, and the system prompt tells the model to follow
  the hint and retry exactly once. Functions should return
  `{ error: "...", message: "..." }`-shaped soft failures for expected
  problems (unknown ids, invalid dates) rather than raising.

### System prompt structure

The prompt is `Assistant::Configurable::STATIC_INSTRUCTIONS` (a frozen,
byte-stable constant, which providers can cache as a repeated prefix)
followed by a volatile `## Session context` block: date, formats, currency,
an account roster and category names. The roster collapses to counts beyond
25 accounts, categories beyond 60 names, and both collapse whenever the
configured context window is below 4096 tokens.

A family admin can replace the static half from **Settings → AI Prompts**
without a redeploy; see [Custom System Prompts](#custom-system-prompts).

### Adding a New Assistant Type

To add a custom assistant implementation:

#### 1. Create the implementation class

```ruby
# app/models/assistant/my_custom.rb
class Assistant::MyCustom < Assistant::Base
  class << self
    def for_chat(chat)
      new(chat)
    end
  end

  def respond_to(message)
    # Your implementation here
    # Must create and save an AssistantMessage
    assistant_message = AssistantMessage.new(
      chat: chat,
      content: "My custom response"
    )
    assistant_message.save!
  end
end
```

#### 2. Register the implementation

```ruby
# app/models/assistant.rb
REGISTRY = {
  "builtin" => Assistant::Builtin,
  "external" => Assistant::External,
  "my_custom" => Assistant::MyCustom
}.freeze
```

#### 3. Add validation

```ruby
# app/models/family.rb
ASSISTANT_TYPES = %w[builtin external my_custom].freeze
```

#### 4. Use the new type

```bash
# Global override
ASSISTANT_TYPE=my_custom

# Or set per-family in the database
family.update(assistant_type: "my_custom")
```

### Integration Points

#### Pipelock Integration

For external assistants, Pipelock can scan traffic:
- **Outbound:** Sure -> agent (via `HTTPS_PROXY`)
- **Inbound:** Agent -> Sure /mcp (via MCP reverse proxy on port 8889)

See the [External AI Assistant](#external-ai-assistant) and [Pipelock](pipelock.md) documentation for configuration.

#### OpenClaw/WebSocket Support

The `Assistant::External` implementation currently uses HTTP streaming. Future implementations could use WebSocket connections via OpenClaw or other gateways.

**Example future implementation:**

```ruby
class Assistant::WebSocket < Assistant::Base
  def respond_to(message)
    # Connect via WebSocket
    # Stream bidirectional communication
    # Handle tool calls via MCP
  end
end
```

Register it in the `REGISTRY` and add to `Family::ASSISTANT_TYPES` to activate.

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
probes aren't traced in either: they carry no family data and run each time an admin opens the
health page. The mode follows the variables you already set:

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

The LLM usage page shows one row per AI call. A call that took several requests (a retried
`429` or `503`, for example) opens to show each request with its status, tokens, cost and error,
and the totals count calls. If you query the `llm_usages` table yourself, group by
`COALESCE(call_id, id)` to count calls: older rows, and rows from features that don't use the
transports, have no `call_id` and are calls of one request.

### Outbound proxy

Sure resolves the proxy the same way for the clients listed below: `HTTPS_PROXY`, then
`HTTP_PROXY`, whatever the scheme of the server it calls, honouring `NO_PROXY` (CIDR blocks such
as `10.0.0.0/8` included). Loopback addresses (`127.0.0.0/8`, `::1`, `localhost`) never go
through the proxy. `NO_PROXY` matches a host exactly as written: `127.0.0.1` doesn't cover
`localhost`.

Sure doesn't look a host name up to decide whether it is loopback, so any other name for the
local machine, such as `ip6-localhost` or an alias in `/etc/hosts`, goes through the proxy unless
`NO_PROXY` covers it. A name entry in `NO_PROXY` matches by name. An IPv4 address or CIDR entry
(`127.0.0.0/8`) is matched against the address the name resolves to, so it covers an alias of
`127.0.1.1` too; IPv6 entries such as `::1` never match. If you upgrade with a proxy set and call a
local service by such a name, add that name to `NO_PROXY`. Add any self-hosted provider host on your
own network to `NO_PROXY` too: with only `HTTPS_PROXY` set, `MEMPOOL_SPACE_URL=http://mempool.lan`
used to connect directly and now goes through the proxy, which may not reach it.

For agent discovery, Langfuse eval API calls, Trade Republic login and session calls, and the bank,
brokerage and crypto providers built on HTTParty (`include ProxiedHttparty`), `localhost.` (with
the trailing root dot) is loopback too, and a proxy value without a scheme (`proxy.internal:8888`)
is read as `http://`. A proxy value Sure can't read is
logged as a warning (`Invalid proxy URL ignored`) and ignored, so the call goes direct, outside
the proxy. An `https://` proxy value is not supported for these calls, because Ruby's Net::HTTP
can't tunnel HTTPS requests through it: it is logged as a warning and ignored the same way, so use
`http://`. If outbound traffic must go through the proxy, check the logs for those warnings after
changing the value. The external assistant's chat calls need the scheme: give
`http://proxy.internal:8888`. Without it, they go direct without a warning.

This covers the OpenAI and OpenAI-compatible clients, the external assistant and its agent
discovery, the AI health probes, Langfuse eval API calls (datasets and scores), Trade Republic
login and session calls, and the bank, brokerage and crypto providers built on HTTParty (`include ProxiedHttparty`), so
provider syncs honour `HTTPS_PROXY` and `NO_PROXY` too. A self-hosted SimpleFIN bridge on plain
`http://` is the exception: Sure pins those requests to the address it checked, so they connect
directly even with `HTTPS_PROXY` or `HTTP_PROXY` set, and no warning is logged. Langfuse
traces, live and from evals, are another: their exporter opens its own connection and reads only
`HTTP_PROXY`, so with only `HTTPS_PROXY` set they go direct. Trade Republic's WebSocket connection
opens its own socket and is not proxied yet. Anthropic's client library takes no proxy setting,
so native Anthropic calls that don't use the transports go direct, unless `HTTP_PROXY` is set
(the only variable that library reads).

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

**Full pricing table last verified: October 17, 2026.** Every model
listed in [`config/llm_pricing.yml`](../../config/llm_pricing.yml) was checked
against official sources on that date, except the Claude and OpenAI rows: those
were last reviewed on November 1, 2026, without re-checking the Gemini rows.
The file's `verified_on` supplies the full-table verification date shown on
the LLM usage screen. This is a manual review date, not a claim that providers
changed every price that day. The Mistral rows added on December 26, 2026 were
checked on that date and the full-table date was left alone, so they read as
newer than it.

The **Refresh LLM pricing** workflow runs on every release tag and on demand.
It runs `bin/update_llm_pricing`, which reads
[LiteLLM's price list](https://github.com/BerriAI/litellm/blob/main/model_prices_and_context_window.json)
and then opens a pull request. While that pull request is open, later runs
skip, so nothing overwrites a review in progress. The pull request rewrites listed
rows whose prices changed and adds new Claude and GPT tier releases (for
example `claude-opus-6` or `gpt-6.2-sol`). Its description lists the changes
and any rows LiteLLM does not have. Check each change against the provider's
pricing page before merging. After adding a newer release, point the family or
tier fallback alias at it. Bump `verified_on` only after reviewing every row.

Rates are USD per million tokens at the Standard tier. The source coverage is:

| Models in the code | Official pricing source |
| --- | --- |
| GPT-6 Astra, GPT-6 Sol/6.1 Sol, GPT-6.1 Terra, GPT-6 Luna, GPT-5.6 (and its `gpt-5.6` alias for Sol), GPT-5.6/5.5 Cyber, GPT-5.5, GPT-5.4, GPT-5.3 Codex, GPT-5.2, GPT-5.1, GPT-5, GPT-4.1, GPT-4o, o1/o1-pro, o3, o4-mini, chat-latest (including listed variants) | [OpenAI pricing](https://developers.openai.com/api/docs/pricing) |
| GPT-5.2/5.1 Chat aliases | [GPT-5.2 Chat](https://developers.openai.com/api/docs/models/gpt-5.2-chat-latest), [GPT-5.1 Chat](https://developers.openai.com/api/docs/models/gpt-5.1-chat-latest) |
| o1-mini | [o1-mini](https://developers.openai.com/api/docs/models/o1-mini) |
| Gemini 4 Argon, 3.8/3.7/3.6/3.5 Flash, 3.5/3.1 Flash-Lite, 3.1 Pro, 3 Flash, 2.5 Pro/Flash | [Google pricing](https://ai.google.dev/gemini-api/docs/pricing) |
| Claude Fable 5/5.1, Opus 4/4.1/4.5/4.6/4.7/4.8/5/5.5, Sonnet 4/4.5/4.6/5/5.5, Haiku 4.5/5.5 | [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing) |

#### Dated pricing changes

| Model | Input / output | Latest relevant published date found |
| --- | --- | --- |
| Gemini 4 Argon | $2 / $10 | October 2026: launch promotional pricing through November 30, 2026 ($4 / $20 standard starting December 1, 2026) |
| GPT-6.1 Sol | $2 / $10 | September 29, 2026: launch pricing |
| GPT-6 Sol | $2 / $10 | September 22, 2026: launch pricing |
| GPT-5.6 Sol | $5 / $30 | Current Standard rates verified December 4, 2026; prior $4 / $20 promotion was available at least through November 21. Exact transition date not established. |
| GPT-5.6 Terra | $2 / $12 | July 30, 2026: price reduction |
| GPT-5.6 Luna | $0.20 / $1.20 | July 30, 2026: price reduction |
| Claude Opus 4.7 | $5 / $25 | April 16, 2026: published launch rate; corrects Sure's erroneous $15 / $75 |
| Claude Opus 4.6 | $5 / $25 | February 5, 2026: published base launch rate; corrects Sure's erroneous $15 / $75 |

Dates above come from the [OpenAI changelog](https://developers.openai.com/api/docs/changelog),
the [Gemini API documentation](https://ai.google.dev/gemini-api/docs/pricing),
and the [Opus 4.7](https://www.anthropic.com/news/claude-opus-4-7) and
[Opus 4.6](https://www.anthropic.com/news/claude-opus-4-6) announcements.
For other listed rates, the latest price-change date was **not established**;
their current prices were verified on October 17. Google's pricing page lists
launch promotional pricing for Gemini 4 Argon ($2.00 / $10.00) through November 30, 2026,
and Gemini 3.8, 3.7, and 3.6 Flash through December 31, 2026.

GPT-5.6 Sol was separately rechecked on December 4 against its
[official model page](https://developers.openai.com/api/docs/models/gpt-5.6-sol):
$5 / $30 per million input/output tokens, or $10 / $45 above 272,000 input tokens.
This targeted check does not advance the complete-table `verified_on` date.

#### Context tiers and estimate limits

OpenAI's listed GPT-6 Astra, GPT-6 Sol, GPT-6.1 Sol, GPT-6.1 Terra, GPT-6 Luna,
GPT-5.6, GPT-5.5/Pro and GPT-5.4/Pro
rates increase above 272,000 input tokens: input doubles and output increases
by 50% for the entire request. GPT-5.4 mini/nano retain their flat rates.
Gemini 4 Argon is $2.00 / $10.00 through November 2026 ($4.00 / $20.00 standard starting
December 2026) across its 1,048,576 token (1M) unified context window.
Gemini 2.5 Pro changes from $1.25 / $10 to $2.50 / $15 above 200,000 input
tokens. Gemini 3.1 Pro (and 3.1 Pro Preview) changes from $2.00 / $12.00 to
$4.00 / $18.00 above 200,000 input tokens. Gemini 3.8 Flash, 3.7 Flash, and
3.6 Flash are $0.75 / $3.75 through 2026 ($1.50 / $7.50 starting 2027).
Gemini 3.5 Flash is $1.50 / $9.00, Gemini 3.5 Flash-Lite is $0.30 / $2.50,
Gemini 3.1 Flash-Lite is $0.25 / $1.50, Gemini 3 Flash is $0.50 / $3.00,
and Gemini 2.5 Flash remains $0.30 / $2.50.
Claude Haiku 5.5 changes from $0.10 / $0.50 to $0.50 / $2.50 above 100,000
prompt tokens, counting cache reads and writes. Other Claude models use
standard rates throughout their context window. Claude cache reads cost 0.1x
input, except Opus 5.5 and Sonnet 5.5 (0.05x) and Fable 5.1 (0.025x).
A Claude model released after the last review (for example `claude-opus-6`)
is estimated at the newest listed rate of its family (Fable, Opus, Sonnet or
Haiku) until the table is updated. Likewise, an unlisted release of an OpenAI
tier (for example `gpt-6.2-sol` or `gpt-7-astra`) is estimated at the newest
listed Astra, Sol, Terra or Luna rate. A listed version row covers its dated snapshots but not
later versions, so other unlisted OpenAI models (for example `gpt-5.9`) show
no estimate instead of an older model's rate.

Sure estimates individual requests using these tiers. Aggregate categorization
previews assume short requests. For [OpenRouter's official API endpoints](https://openrouter.ai/docs/cookbook/administration/usage-accounting), saved
usage prefers a valid nonnegative provider-reported `usage.cost` in USD, including
zero, over the token-price estimate. Other endpoints, or responses with absent or
invalid costs, use the bundled estimates. Unknown models can therefore have a
recorded post-call cost even when their pre-run estimate is N/A. Saved usage costs
are not recalculated. Estimates exclude regional premiums,
alternative service tiers, tool charges and audio-specific rates. Anthropic
five-minute cache writes and reads are included when reported. For Claude models
reached through an OpenAI-compatible endpoint, `cached_tokens` are priced at the
Claude cache-read rate. OpenAI and Gemini cache discounts and
cache-write/storage charges are not currently modeled.
Custom endpoints may charge different rates.

For comparison, GPT-4.1 is $2 input / $8 output, GPT-5 is $1.25 / $10,
and GPT-4o mini is $0.15 / $0.60.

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

**Confirm it:** Open **System health → AI status**
(`/admin/system_health?tab=ai`). **Function calling (tools)** reports *Not
supported by the effective provider/model* when the endpoint served the plain
chat check but rejected the same request carrying tools, and *Tools accepted,
but the model called none* when the model answered with text instead of
calling the tool.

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
- `LLM_SYSTEM_PROMPT_RESERVE=256`

That leaves `1280` input tokens. On local or custom models, the fixed prompt can already exceed that budget once you include Sure's instructions, category taxonomy, and schema payloads.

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

**Symptom:** The chat shows "Thinking…" for a while, then an error saying the assistant is not available — but the model does produce a reply and LLM Usage shows tokens were generated.

**Cause:** Three settings interact here, measured over different spans:

- `OPENAI_REQUEST_TIMEOUT` (default `60`) — applies to **each HTTP call** to the model, on its own.
- `ASSISTANT_MAX_TOOL_CALL_ITERATIONS` (default `8`) — how many chained tool-call rounds one turn may make. A turn costs up to `1 + this` model calls. On the final permitted round the model is offered no tools, so it answers in text instead of erroring.
- `AI_RESPONSE_TIMEOUT` (default `90`) — covers the **whole turn**. Its clock starts when the reply's job starts. A message whose job hasn't started within it is given up on too, unless it's still in the queue of a running worker (see [Where AI jobs run](#where-ai-jobs-run-sidekiq-lanes)). A worker answers `RAILS_AI_MAX_THREADS` chats at once (one by default), so a chat can wait in the queue for another one's turn.

Responses from custom OpenAI-compatible providers are **not streamed**, so nothing appears in the chat until the entire reply is generated. Worse, the assistant only shows text once a response actually contains some — a tool-call-only response produces nothing to display — so a turn that chains several tool calls sits on "Thinking…" through all of them. At the defaults the worst case is nine sequential model calls plus eight tool-round executions.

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

`OPENAI_REQUEST_TIMEOUT` and `AI_RESPONSE_TIMEOUT` can also be set at **Settings → Self-Hosting → OpenAI → Timeouts**, which takes effect without a restart when the corresponding environment variable is not configured. Environment variables win over the settings fields. The minimum accepted chat response timeout is `30`.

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

1. **Is external routing active?** Sure uses external mode when `ASSISTANT_TYPE=external` is set as an env var, OR when the family's `assistant_type` is set to "external" in Settings. Check what the pod sees:
   ```bash
   kubectl exec deploy/sure-web -c rails -- env | grep ASSISTANT_TYPE
   kubectl exec deploy/sure-worker -c sidekiq -- env | grep ASSISTANT_TYPE
   ```
   If the env var is unset, check the family setting in the database or Settings UI.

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

The builtin AI assistant uses a system prompt that defines its behavior. The prompt is defined in `app/models/assistant/configurable.rb`. This does not apply to external assistants, which manage their own prompts.

The prompt has two halves: `STATIC_INSTRUCTIONS`, a frozen constant that is
byte-identical on every request (providers cache and discount an
exactly-repeated prefix), and a trailing `## Session context` block holding
everything volatile (date, currency, account roster, categories).

**What you can customize:**
- Tone and personality
- Response format
- Rules and constraints
- Domain expertise

#### In the browser (per family, no redeploy)

A family admin can edit the prompts at **Settings → AI Prompts**. Overrides are
stored per family, so one family's edits never affect another on the same
deployment. Four prompts are editable: the chat system prompt, the transaction
categorizer, the merchant detector and the "Dig in with AI" message. The
categorizer and merchant detector each have one override, whichever provider
runs them. Upgrading from two per-provider overrides keeps the one for the
provider in use; if the two differed, the page shows the other until you next
save it.

Each field opens with its built-in default instructions, or the family override
if one was saved. Leaving a field blank falls back to the default, and clicking
**Reset to default** asks for confirmation before restoring the original text.
A status label and live character counter sit below each field, with an override
cap of 20,000 characters per prompt.

The categorizer and merchant detector ship three built-in variants: a detailed
one for OpenAI, a terse one for smaller models on a custom OpenAI-compatible
endpoint (`OPENAI_URI_BASE` set), and Anthropic's own. An override replaces
whichever one runs, and each field opens with the variant your models receive.
The built-in prompts live in `app/prompts/`, one folder per variant.

Overriding the chat prompt gives up some prompt caching. The static half is
byte-stable so providers discount the repeated prefix; a family that overrides it
gets its own prefix, which no longer shares a cache entry with other families on
the same API key. The first request after each edit also pays full price. The
result is a small, temporary increase in cost.

Evals always score the default. `Eval::Runners::ChatRunner` reads
`STATIC_INSTRUCTIONS` directly, which keeps eval scores reproducible. Editing a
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
2. Edit the `STATIC_INSTRUCTIONS` constant (keep customizations there so the
   prompt stays cacheable; only put genuinely per-request data in the session
   context builders)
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
  text. A scan is refused and fails with the reason. System health shows the PDF vision check as not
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
  over 25 million pixels is refused. A missing `pdftoppm` shows as such on the AI status page.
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
  0.3 rarely filters there. **From a later release the threshold is a setting per embedding
  model**, for both stores, with 0.3 as the default.
- **Embedding dimensions must still match the chunks table.** Sure doesn't ask the model for a
  size (some models refuse it). A model that returns a different size fails clearly
  (`expected 1024 dimensions, got 3072` in the debug log) and nothing is stored. Resolving a
  model whose size doesn't match the database comes in a later release; until then, see
  [Troubleshooting pgvector and embeddings](#troubleshooting-pgvector-and-embeddings) below.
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
- Run the migration with `VECTOR_STORE_PROVIDER=pgvector` to create the `vector_store_chunks` table

```bash
# Required
VECTOR_STORE_PROVIDER=pgvector

# Embedding model configuration
EMBEDDING_MODEL=mxbai-embed-large         # Default: mxbai-embed-large
EMBEDDING_DIMENSIONS=1024                 # Default: 1024 (must match your model)
EMBEDDING_URI_BASE=http://ollama:11434/v1 # Falls back to the OpenAI API Base URL (ENV or Settings) if not set
EMBEDDING_ACCESS_TOKEN=                   # Falls back to OPENAI_ACCESS_TOKEN, or to the token saved in Settings for the OpenAI URL
```

The fallbacks include values saved in **Settings** → **Self-Hosting**. Before this release they
read only `OPENAI_URI_BASE` and `OPENAI_ACCESS_TOKEN` from the environment, so an install that set
its OpenAI endpoint in Settings sent embeddings to `https://api.openai.com/v1/` without a key. The
access token saved in Settings is sent only to the OpenAI URL it was saved with: a separate
`EMBEDDING_URI_BASE` that needs a key needs `EMBEDDING_ACCESS_TOKEN`. `OPENAI_ACCESS_TOKEN` set in
the environment still goes to a separate `EMBEDDING_URI_BASE` when `EMBEDDING_ACCESS_TOKEN` is
empty, as it did before this release. An inherited OpenAI URL without a version, such as
`https://gateway.example`, gets `/v1` as it does for chat.

Sure enables the `vector` extension when it first provisions the chunks table,
provided the database user has permission. If the AI status page reports that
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

> [!WARNING]
> Do not change `EMBEDDING_MODEL` for an existing pgvector index without
> rebuilding it. Vectors created by different models are not comparable, even
> when they have the same dimensions. Back up the database and the source
> documents, then remove the existing documents from Sure. If the new model has
> different dimensions, drop the now-empty chunks table so Sure can recreate it
> with the new vector size:
>
> ```bash
> docker compose -f compose.example.ai.yml exec web bin/rails runner \
>   'ActiveRecord::Base.connection_pool.with_connection { |connection| connection.drop_table(VectorStore::Pgvector::TABLE_NAME, if_exists: true) }'
> ```
>
> Change the embedding settings and restart Sure. Confirm that **System health
> → AI status** reports the new model and dimensions, then upload the source
> documents again. This recreates every embedding with only the new model.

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

Super admins can open **System health → AI status** at
`/admin/system_health?tab=ai`. The tab shows the results of bounded,
non-destructive live checks against the effective configuration:

- OpenAI-compatible and Anthropic providers must return the configured model
  from their models API.
- The configured model must complete one trivial function call, sent the way
  the assistant sends its own tools. A model that serves plain chat but rejects
  or ignores the `tools` parameter cannot answer questions about your data.
- The hosted OpenAI vector-store adapter must answer a list request without
  creating or changing a store.
- The pgvector adapter must have its extension enabled, its chunks table
  present, and successfully execute a query.
- A pgvector embedding endpoint must create one short test embedding, and the
  returned vector must match `EMBEDDING_DIMENSIONS`. The test vector is not
  stored.

The checks run in a Sidekiq worker, where AI work runs, never in the web
request: opening the tab makes no AI request. **Run checks again** queues them
(`Ai::ProbeJob`, on the `ai_background` queue), and the tab reloads
with the results when the worker finishes. A click while a run is queued
queues another; running the checks twice is harmless. So the checks need a
worker running the AI capsule (`RAILS_AI_MAX_THREADS` of at least 1); with
none, the tab says the worker appears to be down. The automatic reload needs
Action Cable on Redis; in development, reload the tab to see the results.

When `OPENAI_URI_BASE` points outside OpenAI's hosted API, the page labels the
selected provider **OpenAI-compatible** and identifies a known effective
provider from the endpoint (for example Ollama, OpenRouter, Together, Kilo, or
Cloudflare Workers AI/AI Gateway). Unrecognized services are shown as **Custom
endpoint**.

Each result shows how long ago it was checked, and is kept for 60 seconds by
default from the end of the run; after that the tab shows it as not checked until the checks run again.
Set `AI_HEALTH_PROBE_CACHE_TTL` to keep results longer, and
`AI_HEALTH_PROBE_TIMEOUT` to change the default five-second request timeout.
Five seconds is too short for a model running on CPU, such as llama.cpp without
a GPU: the function-calling check can take 20 seconds there and shows as a
timeout, so set `AI_HEALTH_PROBE_TIMEOUT=60` or more. The PDF checks give the
model the same output limit an import does (`LLM_MAX_RESPONSE_TOKENS`, or
`ANTHROPIC_MAX_TOKENS`), so a reasoning model has room to answer. Failed checks
are written as system-wide entries in **Settings → Debug logs** and to
`Rails.logger`; endpoints are redacted and credentials are never included.

The results are kept in Sidekiq's Redis, which the web and worker processes
share on every install, so the tab shows them however `Rails.cache` is set up.

#### Which Worker Ran the Checks

A worker can differ from `web` in network access, DNS, proxy rules, or even
which credentials it loaded, especially in Kubernetes deployments using
workload-specific overrides or a Secret updated without a pod restart. Each
run of the checks records the worker process that ran them, and the tab lists
it: its process identity, when it checked, whether its effective
configuration matches what `web` resolved, and the probe outcomes. A
configuration that differs from `web` also means the tab's results, which are
looked up by `web`'s configuration, show as not checked.

A few things this does and doesn't prove:

- **One run checks one worker.** Sidekiq doesn't broadcast a job to every
  process, so a passing result confirms the process named on it is healthy —
  not your whole fleet. With multiple worker replicas, run the checks again
  to sample another; only the 5 most recently checked-in distinct processes
  are kept (`WorkerAiHealth::MAX_RESULTS`) — a 6th eviction can push out an
  older entry before its own `WorkerAiHealth::RETENTION` (15 minutes) is up —
  and a result older than `WorkerAiHealth::STALE_AFTER` displays as **Stale**
  rather than pass/fail.
- **Which settings need a restart depends on how they're set.** Provider,
  model, and API-key settings changed in **Settings → Self-Hosting** are
  stored in the database and take effect automatically for the next request
  or queued job on both `web` and `worker` — no restart needed. Embedding
  configuration, and anything only set through an environment variable, is
  fixed when each container starts; changing it requires restarting or
  recreating **both** `web` and `worker`. The AI status tab labels this
  distinction next to the worker results.

#### Troubleshooting Pgvector and Embeddings

The AI status page reports separate failures for the PostgreSQL storage check
and the embedding endpoint check.

If PostgreSQL reports that the `vector` extension is not enabled, make sure the
database image includes pgvector, then enable the extension as a database owner
or superuser:

```bash
sudo -u postgres psql -d sure_production -c "CREATE EXTENSION IF NOT EXISTS vector;"
```

If `vector_store_chunks` is missing, confirm the migration state and re-run the
conditional vector-store migration with the pgvector provider selected:

```bash
RAILS_ENV=production bundle exec rails db:migrate:status
VECTOR_STORE_PROVIDER=pgvector RAILS_ENV=production bundle exec rails db:migrate:redo VERSION=<migration_version>
```

If the embedding check reports a dimensions mismatch, align
`EMBEDDING_MODEL` and `EMBEDDING_DIMENSIONS` with the embedding provider's
documented vector size. For example, `gemini-embedding-2-preview` returns 3072
dimensions by default, so a matching configuration is:

```bash
EMBEDDING_MODEL=gemini-embedding-2-preview
EMBEDDING_DIMENSIONS=3072
```

Changing only `EMBEDDING_DIMENSIONS` does not reshape an existing pgvector
column. If `vector_store_chunks` was already created with a different size,
back up the database and source documents, remove the indexed documents from
Sure, then alter or recreate the `embedding` column/table before uploading the
documents again. Dropping the empty chunks table lets Sure recreate it with the
new vector size:

```bash
docker compose -f compose.example.ai.yml exec web bin/rails runner \
  'ActiveRecord::Base.connection_pool.with_connection { |connection| connection.drop_table(VectorStore::Pgvector::TABLE_NAME, if_exists: true) }'
```

Restart Sure after changing environment values so the new settings are present
in both web and worker processes. If the embedding live check times out, raise
the health-check probe timeout in the service environment:

```bash
AI_HEALTH_PROBE_TIMEOUT=180
```

If normal AI chat calls also time out, raise `OPENAI_REQUEST_TIMEOUT`
separately; it controls OpenAI-compatible LLM requests, not the health-check
probe budget.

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

Configure it in **Settings → Self-Hosting → AI Assistant**, or with:

```bash
ASSISTANT_TYPE=external
EXTERNAL_ASSISTANT_URL=https://your-agent-host/v1/chat/completions
EXTERNAL_ASSISTANT_TOKEN=your-gateway-token # pipelock:ignore
EXTERNAL_ASSISTANT_MODEL=openclaw/main
```

Configuration behavior:

- `EXTERNAL_ASSISTANT_URL` is the full chat-completions endpoint. Sure sends requests to this URL verbatim; it does not append `/v1/chat/completions`.
- The Settings form requires an agent selection. After the URL and token are saved, Sure requests the sibling `/v1/models` endpoint and shows the returned entries as agent choices. If you change the endpoint or token and the previously selected agent is not offered there, Sure saves the new connection and asks you to pick an agent again.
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
