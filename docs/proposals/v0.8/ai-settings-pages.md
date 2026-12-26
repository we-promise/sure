# AI settings: pages, wording and what each PR changes

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §6 and §15, and the delivery
plans for [7b](pr-7b-instance-ai-pages.md), [7c](pr-7c-family-keys.md), [7d](pr-7d-features-consent.md),
[7e](pr-7e-shadow-embedding-retention.md), [8a](pr-8a-health.md) and [8b](pr-8b-usage.md).
**Status** (2026-12-22): design approved by @josh-sanders from a clickable mock-up. Being built in the
PRs that introduce each page. Where an older document describes a page, a menu entry or a label
differently, this one applies. Routing, consent, spending and storage rules stay where they are,
except for the changes listed here.

## Why

The AI settings work, but they are organised around the database tables (endpoints, routes, keys, consents). At the top of the stack the menu has 9 AI links in two groups, plus Categorization, Classifier and MCP: 12 in all. Problems found in the code and screenshots:

| Problem | Evidence |
|---|---|
| **Turning on Categories or Merchants can do nothing.** Consent is saved, but the work only starts from a rule with an AI action. No page says so. | `Family#turn_on_ai_features!`; the only starters are `Rule::ActionExecutor::AutoCategorize` and `AutoDetectMerchants` |
| One feature is spread over several pages. Documents has its switch on one, its store on a second and its health on a third. | `features/_row`, `documents/show`, `health/_document_store` |
| Two different "Turn off" buttons for one feature: consent, and an "Off" route that needs a warning to explain itself | `family_routes/_feature` |
| Reasoning effort is a free-text box under "Advanced", households don't have it, and chat and Anthropic models ignore it | `routes/_feature`; `Ai::Conversation#request` and `Ai::Transport::Anthropic` never send it |
| "Cloud" and "Local" pills appear throughout, but "local" means the server's network, not the reader's | `settings.ai.locations` |
| Health is a separate, very long page, so you read what's broken in one place and fix it in another | `health/show` renders eight sections |
| AI features is six tall cards, so nobody can see at a glance what is on | 7d screenshots |
| AI health mixes two jobs: checking your AI settings, and monitoring workers, queues and tracing. System health already exists for the second | `health/show`; `Admin::SystemHealthController` redirects `?tab=ai` to it |
| The server's and the household's model lists are two look-alike pages, with nothing to say which one is in force | `routes/index`, `family_routes/index` |
| Adding a model means typing its exact name and ticking its abilities. Only the household form suggests names, and never for a custom server (#6418) | `models/_form`; `Ai::ModelRegistry.models_for` |
| Adding OpenAI asks for name, URL, location, timeout and JSON mode before the key matters | `endpoints/_form` |
| Table words shown to households: "Needs: writes with structured output; judges with judge" | `routes.needs_part` |
| Full-width black "Add" buttons and black list dividers overpower the content | 7b and 7c screenshots, `DS::List` |
| People without AI must still find the classifier, but it sits under Advanced | `_settings_nav` |

**Outcome:** each role finds one obvious place for each job, and a setting always says who it affects.

## Structure

**The AI menu goes from 12 links to 4**, under the heading "AI settings":

| Page | Who sees it | Holds |
|---|---|---|
| **AI features** | Family admins | Everything that uses a language model: Chat, Categories, Merchants, Bills and PDF import. Each has a switch, its state and this month's cost. A feature that's on shows its models, options and which provider gets its data. One that's off says what it does and what turning it on would send. Below: the household's limit, keys and models, then members |
| **Documents** | Family admins | Search inside documents: its switch, kept files and re-indexing. Whoever runs the server also gets the store and its settings here, with their health |
| **Connected agents** | Everyone but guests | Apps connected to Sure (today's MCP page) |
| **Server AI** | Whoever manages the server | Providers, models for each feature, chat options and household limits, each with its own health and cost |

Classifier settings move onto the existing **Categories** and **Merchants** pages, as a panel at the top. Five pages sit behind a link and never in the menu: add a provider, one provider, prompts, usage history, and "Tune how Sure learns".

### AI settings and System health

Two places, two questions. **AI settings** are the four pages above, under one menu heading, "AI settings". **System health** is the page Sure already has.

| | AI settings | System health |
|---|---|---|
| Question | What can AI do here, and is it set up right? | Are Sure and what it runs on working? |
| You go there to | Turn things on, choose, add, change, set limits | Look, and copy details for a bug report. Nothing can be changed |
| Problems shown | Ones you fix there: a wrong key, a provider that can't be reached, no model, a reached limit, no active rule, a store that isn't ready | Ones you fix in the deployment: workers down or behind, workers with different configurations, Redis, email, file storage |
| Who | By role, as below | Super admins. Someone who manages the server but isn't a super admin sees only its AI tab |

- **Which side something goes on:** if you fix it by changing an AI setting, it's in AI settings. If you fix it by changing the server, it's in System health. The exception is a missing part that stops just one feature, such as pgvector for Documents or the PDF renderer for PDF import. That feature's row says so, because that's where people look.
- **System health gets an AI tab** for workers and queues, the last 7 days of calls, tracing and the bug report text. It has no switches or forms, and doesn't list providers again. One line says how many AI settings need attention, with a link.
- **AI settings show no worker or queue details.** If the workers are down, AI features, Documents and Server AI each say "AI work isn't running" once at the top, because otherwise they'd say "Working" while nothing runs. It links to System health, or says "Ask whoever runs this server" to someone who can't open it.
- "Working" on a provider or feature is the result of its last check: it says whether the setting is right.

**A setting's status and cost sit beside it.** "Is it working?" and "what does it cost?" are asked about the same feature or provider, and a limit that's been reached stops AI just as an outage does. So AI settings have no separate health or spending page. Each row shows both, beside the control that changes them, and a reached limit counts as a problem:

| Today on AI health, Keys and spending, and LLM usage | New home |
|---|---|
| Features that can't run | That feature's row, on AI features and on Server AI |
| Each model's last check | Its provider's row and page |
| Document store check | Documents |
| Run checks | One button at the top of Server AI |
| Cost this month | Total at the top of AI features; each feature's cost on its row; each provider's on its row on Server AI |
| Limit reached | A problem at the top of the page, with a link to the limit |
| Household's limit, own keys and own models | "Our limit, keys and models" on AI features |
| Cost by model, every call, other dates | Usage history, linked from the total |
| Workers down | System health, AI tab. One line on each AI page links to it |
| Workers and queues, last 7 days of calls, configuration loaded by each worker, tracing, text for a bug report | System health, AI tab |
| How often the second model agreed | Beside the comparison model on Server AI, since it helps you choose a model |

**Why Documents is its own page:** the other features need a language model. Documents needs an embedding model and a store. Either half can be set up without the other, so each page only has to explain its own state.

| Set up | AI features | Documents |
|---|---|---|
| Nothing | The setup steps, starting with "Add a language model" | "Document search isn't set up", with its two choices |
| Embedding model and store, no language model | Same as above | Works, and says that only a connected agent can search until chat is set up |
| Language model, no document store | Works, with no mention of documents | "Document search isn't set up. Chat can still find files by name." |
| Jev only | Categories works. The others say "Needs a language model" | "Document search isn't set up" |
| Both | Works | Works |

**Why household and server stay apart:** a household decides for itself, one feature at a time. A server change affects every household. So the two never share a form, and a household row shows the server's part as a fact with a link.

| Role | Sees |
|---|---|
| Guest | Their own AI switch in Preferences |
| Member | The same, plus which features the household has on and what they send, and Connected agents |
| Family admin | AI features, Documents, Connected agents, and the panels on Categories and Merchants |
| Manages the server, one household | The same, plus Server AI and System health's AI tab. One set of models and keys (see "One household, then two") |
| Super admin, several households | The same, plus household limits on Server AI and all of System health |

**Family admins keep every customisation.** With one household, keys and limits are set on Server AI, and models in the feature's row.

| A family admin can still | New home |
|---|---|
| Turn each feature on or off, and turn AI off for a member | AI features |
| Choose, order, add and remove models per feature; use chat's models; go back to the server's | The feature's row |
| Let a connected agent answer chats instead of Sure | The Chat row, when an agent is connected |
| Re-index or delete older documents; choose which files are kept | Documents |
| Set the confidence threshold; allow model comparison | The Categories row |
| Choose a prompt version, or write the household's own | The Prompt line under Chat, Categories and Merchants |
| Add, replace and remove own keys and own models; set the household's limit | "Our limit, keys and models" on AI features |
| Tune the classifier and matcher | Panels on Categories and Merchants |

### One switch for models: "Use chat's models"

Categories, Merchants, Bills and PDF import each have this switch. It starts **on**.

- **On:** the feature uses chat's models, order and thinking, and keeps following them when chat changes. The row shows only the switch, with no model names. A model that can't do the job is skipped. The row speaks up only when none of them can.
- **Off:** the feature's own list appears under the switch. The first time, the list starts with the provider's suggested model, or with chat's. Turning the switch on and off again brings the same list back.
- **No surprises about where data goes.** The choice is saved. If a feature's own last model is deleted, the row says "No model left" and the feature stops. It never moves to chat's provider by itself.
- **It starts on because AI should just work.** Someone who adds one provider gets every feature that provider can do, with nothing else to choose. Cost comes second: each row shows what it costs, and the switch is there for anyone who wants a cheaper model.
- **Changing chat's models doesn't ask households again.** The page says it plainly instead: chat's list names the features that use it too, and each feature's row names its provider. A family admin who wants to decide which company gets the data turns the switch off and chooses models.
- Chat always shows its list. Documents isn't here, because it needs an embedding model.

### Model names: pick from a list (#6418)

**Add a model** shows a list to pick from. Two sources, each doing what it's good at:

| Source | Used for |
|---|---|
| The provider's own list, asked for with the saved key | **Which** models can be used now. Works for any server that lists its models: Ollama, LM Studio, LiteLLM, OpenRouter and custom addresses |
| RubyLLM's catalogue, which comes with the gem and needs no network | **What** each one can do, and its price. It's also the list when the provider can't be reached |

- The provider's list decides, because the catalogue can include retired models.
- A model found in the catalogue is added with one tap, abilities and prices filled in. For any other, the form opens with the name filled in, and asks what the model can do.
- Ollama, LM Studio and llama.cpp can say what a model does, so the form starts from their answer. Otherwise it says the ticks are a guess. The context window is filled in only from a running model, because servers also list the longest one a model was trained for.
- Models that no Sure feature can use, such as speech and image models, are left out when the catalogue says so.
- Typing a name always works. If the list can't load, one line says why and nothing is blocked.
- Listing never runs a model, so it costs nothing.
- RubyLLM can also refresh its catalogue from providers, but Sure won't use that. It uses one set of keys for the whole app, while Sure's keys belong to each provider and household, and it replaces the shared catalogue.

### Prompts: a version, or your own words

Chat, Categories and Merchants have a **Prompt** line in their row.

- **The row shows the version in use**, with **Edit**, which opens the prompt's page. The version and the words are both set there, with one Save.
- **Categories and Merchants** can be **Automatic · Standard · Simple · For Claude · Our own**. Automatic is the default and says which one it picked, for example "Automatic (Simple)".
- **What the versions are.** Simple adds an example of the answer's format, for small models and servers that ignore strict formatting. It isn't much shorter. The tip says this.
- **Automatic** picks For Claude on Anthropic, Standard on OpenAI's own service, and Simple on every other compatible server. That is what Sure already does for servers set up with the old variables.
- **Our own** starts from the version in use. Choosing another version later keeps the household's words but stops using them, so there's nothing to reset or lose.
- **Chat** has one version, so its choices are Automatic and Our own. "Dig in with AI", the question sent from an insight, is on the same page.
- The Merchants choice also covers finding websites and logos. **Bills and PDF import** have no Prompt line: Bills picks its version automatically, PDF import has only one, and neither can be edited today.

### Agents that answer chat: any agent, set up like a provider

"Agent" means anything with an OpenAI-style chat address: Hermes, OpenClaw (AlphaClaw runs OpenClaw), or one of your own.

| Step | Where | Who |
|---|---|---|
| 1. Add it: address and key | **Server AI → Add provider**. Hermes and OpenClaw are in the list, marked "Agent · answers chats only". **Not listed?** has **Set up an agent** | Manages the server |
| 2. Let it look things up in Sure | **Connected agents**, which gives its address for Sure. The agent's page links there | Whoever's data the agent should see |
| 3. Let it answer | **AI features → Chat**, "Let hermes answer chats" | Each household's admin |

- The two directions stay separate: Server AI is for agents Sure calls, and Connected agents is for agents that call Sure. Each page says so in one line and links to the other.
- Server AI lists agents in their own section, "Agents that can answer chats", apart from chat's models. Adding one puts it there. It answers nothing until a household turns it on.
- **Several agents:** the first answers and the next takes over if it's down, as today. The server's order decides. The switch then says "Let an agent answer chats" and names them all.
- **Only an agent, no language model:** Chat can be turned on and the agent answers. The other features say "Needs a language model".
- An agent's page has its address, key, model name (or which agent, for OpenClaw), chat header and who can use it.
- **Chat header** tells the agent which chat a message belongs to, so each chat keeps its own memory. The preset fills it in.

### Documents: the page follows the store

The store comes first, because it decides everything below it:

| | This server's database (pgvector) | OpenAI | Qdrant |
|---|---|---|---|
| What is sent out | Pieces of text, to the embedding model | Whole files, which OpenAI keeps | Nothing |
| Embedding model | You choose | None to choose. OpenAI does it | None |
| Progress | Ready once indexed | "Processing" until OpenAI finishes. Scans with no text can't be read | None |
| A household's own key | Pays for the embedding model | Puts that household's files in its own OpenAI account | None |
| Changing it | Documents need re-indexing | Documents need re-indexing | Documents need re-indexing |

- **OpenAI** appears once for each provider that can keep documents.
- **Qdrant isn't built in Sure yet**, so running a Qdrant server wouldn't help. On `main` and in this stack, all five operations in `app/models/vector_store/qdrant.rb` only raise "not yet implemented", and `docs/hosting/ai.md` says the same. It's not offered. A server already set to it sees a warning and the choices that do work.
- **Once Qdrant is built**, which is separate work, its page is the database's page (you choose the embedding model, and pieces of text are sent) plus its address and whether a key is set, both read-only from `QDRANT_URL` and `QDRANT_API_KEY`.
- **The provider is set up here too.** Below the store and embedding model is the provider behind them: its state, cost, address, key and monthly limit. It's the same saved provider Server AI lists, so the section says what else uses it. **Add a model or provider** opens over the page and comes back with the new choice selected, to save. Timeout, retries and JSON mode stay on the provider's own page.
- **Server AI** still lists every provider, each with what uses it.
- **Household admins** see only their own counts: how many documents can be searched, are processing or can't be read. Totals for the whole server appear only under "For this server".

**Where uploaded files are kept** (Active Storage) belongs to System health, which already shows it. It holds every upload in Sure, including receipts, logos and exports, and it's set in the deployment. Documents has only a tip on the two "Keep" switches, naming the kind of storage, such as "this server's disk". It never names the bucket or a key.

### Thinking: one choice beside each model

Each model in a list has a **Thinking** menu, and it covers both on/off and effort: **Model's default · Off · Low · Medium · High**. It shows only for models that can think, and saves at once.

- It's set per feature, because the same model may need to think for chat but not to pick a category.
- It appears wherever a list does: under Chat, under a feature with "Use chat's models" off, and in a household's own lists.
- Its tip says: "More thinking is slower and costs more."
- A level set in a config file that isn't in the menu, such as `xhigh`, is shown and kept.

### One household, then two

**With one household**, hide its own keys, own models, own lists and own spending limit, because the server's are already theirs. Hide them only when all of these hold; otherwise show them:
- `family.only_household?` and the admin `manages_instance_settings?`
- the server pages can be edited (`Ai::ConfigEdit.editable?`), so an `ai.yml` server never leaves its admin with nothing to change
- the household has no own key, model, list or limit already, so nothing in force is ever invisible

Models are then chosen in the feature's row, and Server AI leaves out "Models for each feature", so there is one place to choose. The pages say so:
- AI features: "Your household is the only one on this server, so choices here are for the whole server." Shown once, at the top of AI features. The switch and list save to the server.
- Our limit, keys and models: "Your household is the only one on this server, so the server's keys are yours. **Server AI**. If another household joins, you can add keys and models just for yours."

**Before a second household joins**, the Self-hosting sign-up and invite section says: "A new household can use this server's AI providers, and their cost goes on this server's keys." Show it when a provider has a key, with a link to Server AI for its limit.

**When it joins**, the rule stops matching by itself. No job, stored flag or data copy:

| | What happens |
|---|---|
| What the first household runs | Nothing changes: same models, keys, prompts and switches |
| Own keys, models, lists and limit | Appear for both households' admins, unset. **Choose our own** starts from the list in use |
| The new household | Every AI feature is off until its admin turns it on |
| Server keys and models | Shared by both. Household limits appears on Server AI for a super admin |
| A first-household admin who isn't a super admin | Loses Server AI (today's rule), and keeps their choices through the household controls |

Until a household makes a choice of its own, its feature rows and "Our limit, keys and models" show: "Other households share this server's models and keys. You can choose your own."

**If it goes back to one**, own choices stay in force and visible. The simple view returns only once the admin removes them.

### Rules for every page

- **Settings are never hidden.** No setting sits in a section someone has to open, whether it's called "Settings" or "Advanced". Only a switch hides anything: when it's off, the settings that depend on it aren't shown, because they do nothing. Rarer settings come last under a plain heading, already filled in. Only information may be closed: how to connect, every call, what each feature sends.
- **A switch applies at once, with no confirmation.** So the row says what will be sent, and to whom, before it's turned on. Anything that deletes data still asks first.
- **Status words:** Working, Not checked yet, Checking, Can't be reached, Key refused, Limit reached, No model left, Needs your agreement. "Working" is only for a model whose last check passed.
- **Say it once.** A problem is one line in the row that has it, with its fix beside it. The top of the page only counts them.
- **Tips.** Explanations go in Sure's ⓘ tip (`DS::Tooltip`), beside the label. Errors, what a feature sends before it's turned on, costs and anything that can't be undone stay visible as text.
- **Phones first.** One column at 375 px with no sideways scrolling. Label and switch share a line, and everything else stacks. Buttons drop below their text when a translation is long. Tap targets are at least 44 px, and tapping a switch's label works too. Each model has one ⋮ menu (`DS::Menu`) in place of three small buttons.
- **Say where data goes, not "Cloud" or "Local".** Lists show the provider's name only. Where privacy matters, say "openai, an outside service" or "ollama, on this server's own network".
- **Every control has its own name** for screen readers, such as "Use chat's models for Categories" or "Thinking for gpt-small". Each feature is a section with a heading. After Move up or Move down, focus stays on that model.
- **Links land on the thing.** Banners, emails and redirects go to `#<feature>` or `#<section>`.
- **Words:** say *AI provider* and *Models for each feature*. Household pages never say "endpoint" or "route", and name abilities only where an admin describes their own model. Config keys, classes, tables and paths keep the old words; the docs map them in one line.
- **Saving:** a switch applies at once. A form has one Save and uses checkboxes, not switches. Saving one thing never clears something typed elsewhere on the page.
- **Primary button:** at most one per page, sized to its text. Where a page has several Save buttons, they're secondary.
- **Locked:** show the value and who can change it. Keep `_read_only_banner` for `AI_CONFIG` and the old variables. Health and Run checks still work there.
- **State:** derived from role and configuration, never a stored "simple/complex" mode.

One new setting (7b) and one new column (7c) for "Use chat's models", and one new column (7c) for a household's thinking choice. No config-file change: a file or the old variables still list each feature's models, so those servers run exactly as before. Thinking set on chat or on an Anthropic model starts to take effect. The pages removed here were never released, so they need no redirects.

## Mock-ups

Drawn at phone width, because that's the harder case. A wide screen uses the same order and puts each model on one line. Names and figures are samples. Capitals only mark section headings; Sure's own headings aren't in capitals. `(on )` and `( off)` are switches, `[ ]` buttons, `[ v ]` menus, `ⓘ` a tip, `⋮` a menu with Move up, Move down and Remove, `>` a link, `+` closed information.

### 1. AI features

A server with other households.

```
┌─ AI features ────────────────────────────────┐
│ $3.97 this month             Usage history > │
│ 1 feature needs attention                    │
├──────────────────────────────────────────────┤
│ Chat ⓘ                                 (on ) │
│ Working · $0.10                              │
│                                              │
│ This server's models ⓘ                       │
│ 1  gpt-large     openai                      │
│ 2  qwen-local    ollama                      │
│ Categories and PDF import use these too      │
│ [ Choose our own ]                           │
│                                              │
│ Prompt ⓘ  Automatic                   Edit > │
├──────────────────────────────────────────────┤
│ Categories ⓘ                           (on ) │
│ ! No active rule uses this                   │
│ [ Add rule ]                                 │
│ $3.87 · Sent to openai or ollama             │
│                                              │
│ Use chat's models ⓘ                    (on ) │
│ Compare with a second model ⓘ         ( off) │
│ Prompt ⓘ  Automatic (Standard)        Edit > │
├──────────────────────────────────────────────┤
│ Merchants ⓘ                           ( off) │
│ Works out who each payment was to. Sends     │
│ transaction details to openai, an outside    │
│ service, or ollama, on this server's own     │
│ network. Adds a rule for new transactions.   │
├──────────────────────────────────────────────┤
│ Bills ⓘ                               ( off) │
│ Suggests how to set up a repeating bill.     │
│ Sends transaction details to openai, an      │
│ outside service, or ollama, on this server's │
│ own network.                                 │
├──────────────────────────────────────────────┤
│ PDF import ⓘ                           (on ) │
│ Working · Sent to openai or ollama           │
│                                              │
│ Use chat's models ⓘ                    (on ) │
├──────────────────────────────────────────────┤
│ OUR LIMIT, KEYS AND MODELS                   │
│                                              │
│ On this server's keys ⓘ                      │
│ $3.96 of $20.00                              │
│                                              │
│ On our keys                                  │
│ $0.01                                        │
│ Monthly limit (US$), blank for none          │
│ [               ]  [ Save ]                  │
│                                              │
│ anthropic · our key works                  ⋮ │
│ openai · server's key        [ Add our key ] │
│                                              │
│ claude-fast · our own model                ⋮ │
│ [ Add a model ]                              │
├──────────────────────────────────────────────┤
│ MEMBERS ⓘ                                    │
│ Sam                                    (on ) │
│ Alex · hasn't turned AI on             (on ) │
└──────────────────────────────────────────────┘
```

What the tips say:

| Tip | Text |
|---|---|
| Chat | Answers questions about your finances. Sends your messages, the financial data it looks up and stored statement text to openai, an outside service, or ollama, on this server's own network. |
| This server's models | Other households use these too. The second is used if the first is down. |
| Use chat's models | Uses the same models and thinking as chat, and changes when chat does. Turn off to choose which models, and which companies, get this data. |
| Prompt | Automatic picks the version that suits the model. Simple adds an example answer, for small models. |
| Members | Turn off to stop someone using chat, bills and document search. |

### 2. A feature with its own models

"Use chat's models" is off, so the list appears.

```
┌─ Categories ─────────────────────────────────┐
│ Use chat's models ⓘ                   ( off) │
│                                              │
│ 1  gpt-small                               ⋮ │
│    openai                                    │
│    Thinking ⓘ  [ Low             v ]         │
│                                              │
│ 2  qwen-local                              ⋮ │
│    ollama                                    │
│    Thinking ⓘ  [ Off             v ]         │
│                                              │
│ [ Add a model ]                              │
└──────────────────────────────────────────────┘
```

On a wide screen:

```
┌─ Categories ─────────────────────────────────────────────────────────────────┐
│ Use chat's models ⓘ                                                   ( off) │
│ 1  gpt-small     openai      Thinking ⓘ [ Low             v ]              ⋮ │
│ 2  qwen-local    ollama      Thinking ⓘ [ Off             v ]              ⋮ │
│ [ Add a model ]                                                              │
└──────────────────────────────────────────────────────────────────────────────┘
```

A household on a shared server sees the same, headed "Our own models", with **Use the server's models** below.

### 3. Chat, when an agent is connected

Without an agent, this switch isn't there. It uses the agent's name; Hermes is only the example.

```
┌─ Chat ───────────────────────────────────────┐
│ Let hermes answer chats ⓘ              (on ) │
│ Everyone's chats, and the data they look     │
│ up, go to hermes.                            │
│                                              │
│ Chat's models ⓘ                              │
│ Used by Categories and PDF import, not chat  │
│ 1  gpt-large                               ⋮ │
│    openai                                    │
│    Thinking ⓘ  [ Medium          v ]         │
└──────────────────────────────────────────────┘
```

The line under the switch is there when it's off too. The tip: "It replies using its own model, not the ones below."

### 4. AI features with no language model, and turning a feature on

The same page whether nothing is set up or only an embedding model is. The features are listed so people can see what AI would do, without switches that can't work. Someone who can't manage the server sees "Ask whoever runs this server to add one" in place of the button.

```
┌─ AI features ────────────────────────────────┐
│ SET UP AI                                    │
│                                              │
│ 1  Add a language model                      │
│    [ Add provider ]                          │
│                                              │
│ 2  Choose what AI does                       │
│    Once a language model is added            │
│                                              │
│ 3  Use AI ⓘ                           ( off) │
├──────────────────────────────────────────────┤
│ Chat                                         │
│ Answers questions about your finances        │
│ Categories                                   │
│ Sorts new transactions for you               │
│ Merchants                                    │
│ Works out who each payment was to            │
│ Bills                                        │
│ Suggests how to set up a repeating bill      │
│ PDF import                                   │
│ Reads transactions from statements           │
├──────────────────────────────────────────────┤
│ Categories can also be filled in from your   │
│ history, without AI.                         │
│                                 Categories > │
└──────────────────────────────────────────────┘
```

Turning a feature on applies at once. A short notice then says what else happened: "Categories is on. Added a rule for new transactions and emailed your household."

If a feature later needs to send **more kinds of data** than the household agreed to, it pauses and asks. The switch stays on, and turning it off withdraws the agreement:

```
┌─ PDF import ─────────────────────────────────┐
│ PDF import ⓘ                           (on ) │
│ ! Paused. It would now also send page images │
│ to openai, an outside service.               │
│ [ Allow ]                                    │
└──────────────────────────────────────────────┘
```

If a feature is on and its provider is removed, the switch stays so it can still be turned off. Only a feature that's off and can't run has no switch.

### 5. Server AI: settings, health and cost

With one household, "Models for each feature" and "Household limits" aren't there.

```
┌─ Server AI ──────────────────────────────────┐
│ $12.40 this month             [ Run checks ] │
│ 2 things need attention >                    │
│ Checks send small test requests, which paid  │
│ providers charge for. Your data isn't sent.  │
├──────────────────────────────────────────────┤
│ PROVIDERS                   [ Add provider ] │
│                                              │
│ openai                              Manage > │
│ Working · $12.40 of $50.00                   │
│                                              │
│ ollama                              Manage > │
│ ! Can't be reached                           │
├──────────────────────────────────────────────┤
│ MODELS FOR EACH FEATURE ⓘ                    │
│                                              │
│ Chat                                         │
│ 1  gpt-large                               ⋮ │
│    openai                                    │
│    Thinking ⓘ  [ Medium          v ]         │
│ [ Add a model ]                              │
│ Every feature with "Use chat's models" on    │
│ uses these too.                              │
│                                              │
│ Categories                                   │
│ Use chat's models ⓘ                    (on ) │
│                                              │
│ Merchants                                    │
│ Use chat's models ⓘ                    (on ) │
│                                              │
│ Bills                                        │
│ Use chat's models ⓘ                    (on ) │
│                                              │
│ PDF import                                   │
│ Use chat's models ⓘ                    (on ) │
│ ! None of chat's models can read PDFs. Add   │
│ one to chat, or turn this off to choose one. │
├──────────────────────────────────────────────┤
│ CHAT                                         │
│ Time limit ⓘ         [ 90 ] seconds          │
│ Rounds of lookups ⓘ  [ 8  ]                  │
│ Answer chat first ⓘ  [x]                     │
│                                     [ Save ] │
├──────────────────────────────────────────────┤
│ HOUSEHOLD LIMITS ⓘ                           │
│ Monthly, in US$. Blank for none.             │
│                                              │
│ Smith · $3.96 this month                     │
│ [ 20.00         ]  [ Save ]                  │
│ Jones · $8.44 this month                     │
│ [               ]  [ Save ]                  │
└──────────────────────────────────────────────┘
```

If the workers are down, one line appears under the total: "! AI work isn't running. **System health**".

**When a file or the old variables set up AI**, the same pages show plain values, not greyed-out controls. Household admins keep every household choice.

```
┌─ Server AI ──────────────────────────────────┐
│ Set up in this server's AI config file.      │
│ To change it, edit the file and restart ⓘ    │
│                                              │
│ $12.40 this month             [ Run checks ] │
├──────────────────────────────────────────────┤
│ PROVIDERS                                    │
│ openai                             Details > │
│ Working · $12.40 of $50.00                   │
├──────────────────────────────────────────────┤
│ MODELS FOR EACH FEATURE                      │
│ Chat: gpt-large                              │
│ Categories: gpt-small                        │
│ Merchants: same as chat                      │
└──────────────────────────────────────────────┘
```

**System health, AI tab.** To look at, not to change:

```
┌─ System health ──────────────────────────────┐
│ [ Background jobs ] [ Configuration ] [ AI ] │
├──────────────────────────────────────────────┤
│ AI WORKERS                                   │
│ Running · 1 worker                           │
│                                              │
│ Chat                               0 waiting │
│ PDFs and documents                 2 waiting │
│ Background work                   14 waiting │
│ Oldest has waited 40 seconds                 │
├──────────────────────────────────────────────┤
│ LAST 7 DAYS ⓘ                                │
│ gpt-large · 212 calls                        │
│ 1 unusable · 0 failed over                   │
│ qwen-local · 1,904 calls                     │
│ 37 unusable · 4 failed over                  │
├──────────────────────────────────────────────┤
│ CONFIGURATION                                │
│ Set by: these settings pages                 │
│ Every worker has the same settings           │
│ Tracing: off                                 │
├──────────────────────────────────────────────┤
│ 1 AI setting needs attention     Server AI > │
│ [ Copy details for a bug report ]            │
└──────────────────────────────────────────────┘
```

### 6. A provider

The form asks only for what's needed to connect. Everything else is already filled in and can be changed on the provider's page. A provider at your own address asks for its address, and a key if it has one.

```
┌─ Add OpenAI ─────────────────────────────────┐
│ Your data goes to OpenAI.                    │
│                                              │
│ Key                              Get a key > │
│ [                                        ]   │
│ Monthly limit in US$, blank for none ⓘ       │
│ [                                        ]   │
│                                              │
│ Saving sends a small test request, which     │
│ OpenAI charges for. Its name, timeout and    │
│ other settings can be changed afterwards.    │
│                             [ Add provider ] │
└──────────────────────────────────────────────┘
```

The provider's page:

```
┌─ ollama ─────────────────────────────────────┐
│ ! Can't be reached · checked 2 min ago       │
│ Used by Documents                            │
├──────────────────────────────────────────────┤
│ MODELS                                       │
│ embed-small                             Edit │
│ [ Add a model ]                              │
├──────────────────────────────────────────────┤
│ CONNECTION                                   │
│ Address                                      │
│ [ http://ollama:11434/v1                 ]   │
│ Key, if it needs one                         │
│ [                                        ]   │
│ [x] On your own network ⓘ                    │
│ Monthly limit in US$, blank for none ⓘ       │
│ [                                        ]   │
│                                              │
│ REQUESTS                                     │
│ Name                 [ ollama      ]         │
│ Timeout ⓘ            [ 600 ] seconds         │
│ JSON mode ⓘ          [ Automatic   v ]       │
│ Tries again ⓘ        [ 0   ]                 │
│ ...                                          │
│                                     [ Save ] │
├──────────────────────────────────────────────┤
│ [ Delete provider ]                          │
└──────────────────────────────────────────────┘
```

The tip for "On your own network": "Sure sends it fewer requests at once, and tells people their data stays on this server's own network."

### 7. Usage history, Categories, Connected agents, Preferences

```
┌─ Usage history ──────────────────────────────┐
│ [ This month ]  [ Choose dates ]             │
│ Total                                  $3.97 │
├──────────────────────────────────────────────┤
│ Categories                             $3.69 │
│ gpt-small                                    │
│ Categories, second model               $0.18 │
│ Chat                                   $0.10 │
│ gpt-large, claude-fast                       │
│ PDF import                          No price │
│ qwen-local                                   │
├──────────────────────────────────────────────┤
│ + Every call                                 │
└──────────────────────────────────────────────┘
```


```
┌─ Categories ─────────────────────────────────┐
│ HOW NEW TRANSACTIONS GET A CATEGORY ⓘ        │
│                                              │
│ 1  Your rules                    12 active > │
│ 2  Learned from your history ⓘ         (on ) │
│    Right 87% of the time              Tune > │
│ 3  AI ⓘ                                (on ) │
│    Working                        Settings > │
├──────────────────────────────────────────────┤
│ Groceries                                    │
│ Transport                                    │
│ ...                                          │
└──────────────────────────────────────────────┘
```


```
┌─ Connected agents ───────────────────────────┐
│ https://sure.example.com/mcp        [ Copy ] │
│ + How to connect                             │
├──────────────────────────────────────────────┤
│ Claude · since 3 December         [ Revoke ] │
│ Can read and change everything you can ⓘ     │
└──────────────────────────────────────────────┘
```


```
┌─ Preferences > AI ───────────────────────────┐
│ Use AI ⓘ                               (on ) │
│                                              │
│ Your household has on:                       │
│ Chat, Categories, PDF import, Documents      │
│ + What each one sends                        │
└──────────────────────────────────────────────┘
```

### 8. Documents

**This server's database**, as seen by someone who runs the server. Other family admins see only the part above "For this server".

```
┌─ Documents ──────────────────────────────────┐
│ Search inside documents ⓘ              (on ) │
│ 42 documents can be searched                 │
│                                              │
│ 3 need re-indexing ⓘ                         │
│ [ Re-index ]  [ Delete older copies ]        │
│                                              │
│ Keep uploaded documents ⓘ              (on ) │
│ Keep statement files ⓘ                 (on ) │
├──────────────────────────────────────────────┤
│ FOR THIS SERVER                              │
│                                              │
│ Store ⓘ                                      │
│ [ This server's database             v ]     │
│ Working · 1,240 pieces of text     [ Check ] │
│                                              │
│ Embedding model ⓘ                            │
│ [ ollama / embed-small               v ]     │
│ Match score ⓘ        [ 0.35 ]                │
│                                              │
│ Changing the store or model stops searches   │
│ until each household re-indexes.             │
│                                     [ Save ] │
└──────────────────────────────────────────────┘
```

While it's off, the row says what turning it on would send. Once it's on, the tip does: "Pieces of your documents go to ollama, on this server's own network. The text stays in this server's database."

**OpenAI's store.** The embedding model goes, and the page says that whole files are sent.

```
┌─ Documents ──────────────────────────────────┐
│ Search inside documents ⓘ              (on ) │
│ 40 documents can be searched                 │
│ 2 processing · 1 can't be read ⓘ             │
│                                              │
│ Keep uploaded documents ⓘ              (on ) │
│ Keep statement files ⓘ                 (on ) │
├──────────────────────────────────────────────┤
│ FOR THIS SERVER                              │
│                                              │
│ Store ⓘ                                      │
│ [ OpenAI (openai)                    v ]     │
│ Working                            [ Check ] │
│ Whole files are sent to OpenAI and kept      │
│ there until they're deleted in Sure.         │
│                                              │
│ Match score ⓘ        [ 0.30 ]                │
│                                              │
│ Changing the store stops searches until each │
│ household re-indexes.                        │
│                                     [ Save ] │
└──────────────────────────────────────────────┘
```

With the household's own OpenAI key, the tip adds: "They're kept in your household's own OpenAI account." The tip for "can't be read": "Usually a scan with no text in it."

**Set to Qdrant.**

```
┌─ Documents ──────────────────────────────────┐
│ ! Document search isn't working.             │
├──────────────────────────────────────────────┤
│ FOR THIS SERVER                              │
│                                              │
│ ! Sure can't use Qdrant yet, so nothing is   │
│ indexed. Choose another store.               │
│                                              │
│ Store ⓘ                                      │
│ [ Choose a store                     v ]     │
│                                     [ Save ] │
└──────────────────────────────────────────────┘
```

**No store.** The switch isn't shown until there's something to switch on.

```
┌─ Documents ──────────────────────────────────┐
│ Document search isn't set up.                │
│ Chat can still find files by name.           │
├──────────────────────────────────────────────┤
│ FOR THIS SERVER                              │
│                                              │
│ Store ⓘ                                      │
│ [ This server's database             v ]     │
│ Embedding model ⓘ                            │
│ [ Choose a model                     v ]     │
│ No embedding model yet?  Add provider >      │
│                                     [ Save ] │
└──────────────────────────────────────────────┘
```

If the database has no pgvector, that choice says so and links to the setup guide. Someone who can't manage the server sees only the lines above "For this server" and "Ask whoever runs this server".

**A store, but no language model.**

```
┌─ Documents ──────────────────────────────────┐
│ Search inside documents ⓘ              (on ) │
│ 42 documents can be searched                 │
│                                              │
│ Only a connected agent can search these      │
│ until chat is set up.                        │
│ Connected agents >             Set up chat > │
└──────────────────────────────────────────────┘
```

### 9. Choosing a provider (presets)

Works like **Add a model** (mock-up 10): the list is there when the page opens, and typing filters it. **Set up** opens the form in mock-up 6.

```
┌─ Add provider ───────────────────────────────┐
│ [ Search providers or models             ]   │
│                                              │
│ Anthropic                         [ Set up ] │
│ Chat, categories, merchants, bills, PDFs     │
│                                              │
│ Google Gemini                     [ Set up ] │
│ You choose the model                         │
│                                              │
│ Jev (TypeSafe)                    [ Set up ] │
│ Categories only                              │
│                                              │
│ Ollama                            [ Set up ] │
│ On your own server · You choose the model    │
│                                              │
│ Ollama Cloud                      [ Set up ] │
│ Chat, categories, merchants, bills, PDFs     │
│                                              │
│ OpenAI                    [ Set up another ] │
│ Chat, categories, merchants, bills, PDFs,    │
│ documents                                    │
│ ...                                          │
├──────────────────────────────────────────────┤
│ Not listed? Any service that works like      │
│ OpenAI's will do.                            │
│                                   [ Set up ] │
└──────────────────────────────────────────────┘
```

Typing "gemma" finds the provider that brings that model:

```
┌─ Add provider ───────────────────────────────┐
│ [ gemma                                  ]   │
│                                              │
│ Ollama Cloud                      [ Set up ] │
│ Chat, categories, merchants, bills, PDFs     │
├──────────────────────────────────────────────┤
│ Not listed? Any service that works like      │
│ OpenAI's will do.                            │
│                                   [ Set up ] │
└──────────────────────────────────────────────┘
```

- One list in alphabetical order, from `config/ai/presets`. Ollama Cloud (#6722) appears by itself once merged. The presets come with Sure, so there's nothing to wait for and nothing that can fail to load.
- Typing matches the provider's name, the models it brings and "your own server". **Not listed?** stays in view whatever is typed.
- Providers you run yourself say "On your own server". The others are outside services, and their form says "Your data goes to <company>" before a key is entered.
- A provider that's already added says **Set up another**, for a second key or address.

A provider that brings its own models, such as OpenAI, sets up chat by itself and returns to where the person came from: the setup steps, or Documents with its embedding model chosen. One that doesn't finishes on its own page, then returns:

```
┌─ Ollama Cloud ───────────────────────────────┐
│ Added. Chat has no model yet.                │
│ Use gemma4:31b for chat?                     │
│ [ Use for chat ]                             │
└──────────────────────────────────────────────┘
```

Categories, Merchants, Bills and PDF import follow chat, so this one answer sets them all up.

### 10. Adding a model

The list loads by itself when the page opens. Typing filters it.

```
┌─ Ollama Cloud > Add a model ─────────────────┐
│ [ Search or type a name                  ]   │
│                                              │
│ deepseek-v4-pro                      [ Add ] │
│ Chat, categories, merchants, bills           │
│                                              │
│ gemma4:31b                             Added │
│ Chat, categories, merchants, bills, PDFs     │
│                                              │
│ my-custom-model                   [ Set up ] │
│ Sure doesn't know what this one can do       │
│ ...                                          │
├──────────────────────────────────────────────┤
│ Not listed? Type its full name, then         │
│ [ Set up ]                                   │
└──────────────────────────────────────────────┘
```

While the list loads, and whenever the typed name isn't in it, the typed name comes first:

```
┌─ ollama > Add a model ───────────────────────┐
│ [ my-mod                                 ]   │
│ Loading ollama's models...                   │
│ Use "my-mod"                      [ Set up ] │
└──────────────────────────────────────────────┘
```

When the list can't load:

```
┌─ ollama > Add a model ───────────────────────┐
│ ! ollama can't be reached, so type the name. │
│ [ Model name                             ]   │
│                                   [ Set up ] │
└──────────────────────────────────────────────┘
```

### 11. A prompt's page

```
┌─ Categories prompt ──────────────────────────┐
│ Version ⓘ  [ Our own             v ]         │
│                                              │
│ [ You sort bank transactions into the    ]   │
│ [ household's categories. ...            ]   │
│ [                                        ]   │
│ 993 of 20,000 characters                     │
│                                              │
│                                     [ Save ] │
└──────────────────────────────────────────────┘
```

## Order

Above #6356: 7b, 7c, 7d, 7e, 8a, 8b (each with its translations), 8c, 8d, their translations, then
#6559, #6605 and #6567.

## Changes to each PR

Rework each page in the PR that introduces it, as one extra commit per layer.

### 7b #6421 `feat/ai-instance-pages`: Server AI
- Add `Settings::Ai::ServerController#show` at `/settings/ai/server`, with sections for providers, models for each feature and chat options. It replaces `endpoints#index` and `routes#index`. Their create, update and delete actions stay and redirect to the matching section.
- **Bring down from later layers**, because 7b now needs them: `Ai::Routes.servable_by?` and `Ai::ModelRegistry.models_for` with `REGISTRY_PRESETS` (both from 7c). In 7b the feature row has a name and settings only; its switch comes with consent in 7d, and the "Keep" switches in 7e.
- **Providers.** The new form shows a key and monthly limit for a cloud preset; URL, key and models for a local one. Nothing else is on it. All other fields are visible on the provider's page, under **Connection** and **Requests**, with agent fields only for an agent. Add a `key_url` to presets for **Get a key**. "Custom" also asks for protocol and URL. `endpoints#show` shows status, "Used by", models, its settings form and Delete, all visible. Model forms open in the existing `:modal` frame, as categories do.
- **Choosing a preset.** Turn the picker (`endpoints#new` without a preset) into a searchable list that shares its row and search field with the model list, in `settings/ai/_picker`, using the `list-filter` controller.
  - Each row's `data-filter-name` holds the preset's name, its model names, and "your own server" when its `location` is local.
  - Describe each preset from its models with `Ai::Routes.servable_by?`, or "You choose the model" when it brings none. "Custom" becomes **Not listed?**.
  - `list-filter` reads its list directly, so make it wait for a list that's still loading, then apply what was typed and announce how many match.
  - `list-filter` focuses its field as soon as it loads, which would open a phone's keyboard over the list. Add an option to skip that, and use it on both pages.
- **After adding.** If chat has no model and the provider has one that can chat, its page offers **Use for chat**. This covers presets without `default_routes`, such as Ollama Cloud, Gemini and Ollama. Where a preset brings no models, the page goes straight to **Add a model**. Carry a `return_to` limited to the setup steps and Documents.
- **Model list (#6418).**
  - Add a public `list_models` to the transports, separate from `probe`, whose `Ai::Capsule.check!` refuses calls from a web request. A comment says why listing is allowed there. `Ai::Transport::Compatible` already lists models for its checks (`probe_models`), so share that call, with `/models/user` on OpenRouter. Anthropic uses its own `/v1/models`, page by page. Jev has only its preset's models.
  - Replace the agent-only `endpoints#agent_models` with one action for every provider (server managers only; 7c adds the household's), in a lazy Turbo frame with a 5-second limit. It uses the saved provider's address, key and headers, never the environment's, and no key appears in a log or message.
  - Widen `Ai::ModelRegistry` to look up one model's facts, and add `cohere` and `ollama_cloud` to `REGISTRY_PRESETS`. For a custom server, a listed name gets no catalogue facts, because the same name may be a different model there.
  - Reuse the `list-filter` controller. Build the list on `settings/ai/_picker`, as `_model_picker`, for 7c to use too. The full form stays for **Set up** and **Edit**.
  - This takes the idea and test cases from #3694, which edits a settings field 7b removes. Credit its author in the commit.
- **Agents.**
  - Add presets `hermes.yml` and `openclaw.yml` with `agent: true`, a default address and a chat header. Presets already hold any endpoint field, so this needs no new code. Match "alphaclaw" to OpenClaw in the search.
  - The chat header uses the existing `{session_id}` in `extra_headers` (`Ai::Transport::Http.session_headers`). Hermes's docs name `X-Hermes-Session-Id` for chat completions. Check it against a running Hermes before shipping the preset.
  - `Ai::Transport::Compatible#run_converse` sends `x-openclaw-*` headers to every agent. Send them only to the `openclaw` preset, and to agents saved before presets that have no `{session_id}` header of their own, so existing setups keep their chats' memory.
  - Show **Which agent** (`agent_id`) only for OpenClaw. Other agents are chosen by model name.
  - Adding an agent picks its model from its own list, or asks for the name, then adds it to the end of chat's agents. Agents and models stay in one `chat` route list in the tables; the page shows them as two lists, and saving one keeps the other.
  - Replace "OpenClaw" in general wording and in `docs/hosting/ai.md` with "agent", and keep it as one of the examples.
- **Prompts.** Move `Ai::LegacyEnvConfig.prompt_for` to `Ai::Prompt` as the automatic choice, used whenever a route entry names no prompt. This fixes Anthropic and self-run servers added on the page, which get OpenAI's standard prompt today.
- **Models for each feature.** Chat shows its ordered list. The others show the switch, and their list when it's off. Extract that list to `settings/ai/_model_list` for 7c. Drop the "Needs" line; name the missing ability only when no model qualifies.
- **"Use chat's models".**
  - Save the features that have their own list in a new setting, `ai_own_model_features` (default none), through `Ai::ConfigEdit`.
  - **Upgrades must not move anyone's data.** `Ai::ConfigLoader.load!` records every feature whose list differs from chat's, for every source (file, old variables and the hosting page's settings), and before it returns early on an unchanged digest. No data migration is needed: loading does this for servers whose `ai_routes` are already filled too. A list identical to chat's follows it.
  - Only `PAGE_FEATURES` and what's `saved_with` them can follow chat. `embed` and the comparison features never do.
  - In `Ai::Config.read_tables`, give every other list feature chat's models: no agents, only models that pass `Ai::Routes.servable_by?`, with chat's thinking but not its prompt. Every reader of `routes_for` then follows chat with no change of its own.
  - `enhance_merchants` moves with `detect_merchants` (`Ai::Routes.saved_with`).
  - `AiEndpoint#add_default_routes!` fills lists only for chat, `embed` and features chat's models can't do. The features it fills for the last reason are added to `ai_own_model_features`, or a Jev-only server's Categories would follow a chat list that doesn't exist. For the rest, the preset's suggestion becomes the starting list when the switch is first turned off.
  - Replace `copy_chat` with this switch. A hidden list stays in `ai_routes`, so switching back restores it.
  - `Ai::Config#route_status` and the export use the models in force.
- **Thinking.**
  - Replace the free-text effort box with the menu, saving to the existing `ai_routes.reasoning_effort`: blank for the model's default, `none` for off.
  - Make it work everywhere. Pass it through `ConverseRequest` from `Ai::Conversation#request` to `with_thinking` in `run_converse`. A failover reuses the chat object and RubyLLM can't set a level back to blank, so clear it through `Ai::RubyLlmInternals` before each route. Pass it in `Ai::Transport::Anthropic#run_generate`. On Claude, effort `none` sends nothing, so **Off** must use `with_thinking(false)`. Leave **Off** out of the menu for a model whose catalogue entry has no way to turn thinking off.
  - Turning it off on llama.cpp needs the existing `EFFORT_NONE` option, so move that lookup to `RubyLlmAdapter` for chat to use as well.
  - If a provider refuses the level in chat, retry once without it before any text is shown, as `JsonMode` does for other features. Its check only accepts a 400, so also cover a refusal that arrives with no status.
  - Save a level with its own small update to that one entry. Today's form sends the whole list, so a page left open would bring back a model someone else removed.
  - The other per-model overrides (JSON mode, prompt folder, context window) leave the list. JSON mode and context window are already set on the provider and model. A config file can still set all three, and saving a list keeps them.
- **Documents.** `documents#show` becomes the Documents page for family admins, with the store form in a "For this server" section that only a manager sees and can save.
  - Ask for the store first. Offer the database, and each provider with `vector_store` on. Choosing a store reloads the fields that go with it, through a Turbo frame.
  - The saved data stays as it is. OpenAI's store still means an `embed` route to an embedding model on that provider, which the controller picks. The database offers only embedding models on other providers, since `Ai::Embeddings` skips a provider that keeps documents. The model menu's tip says so.
  - Drop Qdrant from `selectable_stores`, which today still offers it to a server already set to it, and update the test in `documents_controller_test.rb` that expects this. Keep the value readable, so that server or a config file shows the warning instead of failing.
  - The page says what each choice sends before Save, so there's no confirmation. From 7d, households are asked again when the kind of data changes, such as whole files instead of pieces of text.
  - Limit `instance_wide` to `update`, so family admins can open the page, and load `VectorStore::Pgvector.summary` only for managers.
  - The "Keep" tips name the kind of storage from `ConfigurationHealth#storage`.
- **AI features.** Add the shared row partial `features/_row` (name, state and switch, with its settings below when on). The assistant type becomes a switch in the Chat row, "Let <agent> answer chats" (on = `external`), off by default and shown only when an agent is connected. If the agent is later removed while it's on, the row says chats can't be answered until it's turned off. Chat's models stay visible, because other features may follow them. The confidence threshold goes in the Categories row, keeping its preview gate. Delete `categorizations`.
- **"Local" and "Cloud".** Remove the pills from every page. Keep `AiEndpoint#location`, which decides queueing, connection timeouts and which providers take a household key. Presets set it. Only a provider at your own address or "Custom" shows it, as the switch "On your own network", filled in by `Ai::Config::Endpoint.location_for`.
- **Tips and phones.** Give `DS::SettingRow` an `info:` option that puts a `DS::Tooltip` beside the label. Enlarge the tooltip's tap area without moving the icon, and make a tap show it and a tap elsewhere close it, since today it listens only for hover and focus. Make a form field's `label_tooltip` render `DS::Tooltip` too, because the old one can't be reached by keyboard, and name each tip's button ("About Timeout").
- **Rows and switches.** Make `DS::SettingRow`'s label a real label for its switch, with the tip outside it. Give `DS::Menu` an `aria_label:`.
- **Instant saves** replace only their own row, in its own Turbo frame. The model list uses a `DS::Menu` for Move up, Move down and Remove.
- **Shared.** `DS::List` dividers use `border-divider`. The menu gets AI features, Documents and Server AI. Point the hosting page's AI link at Server AI. Each PR that moves a page also updates `SettingsHelper::SETTINGS_ORDER`.

### 7c #6443 `feat/ai-family-keys`: own limit, keys and models
- Put "Our own models" in each feature row, using `_model_list`. Delete `family_routes#index`; keep `update`, `customise` and `destroy`.
- Give households the same "Use chat's models" switch, replacing their `copy_chat`. Add `follows_chat` (boolean, default false) to `ai_family_routes` in a new migration. `Family::AiSettings#ai_routes_for` uses the household's chat models when its route follows chat, or when it has no route and the server's feature follows chat. `AiFamilyRoute.left_empty` skips routes that follow chat.
- Add `reasoning_effort` to `ai_family_route_entries`, in the same migration, with the same menu and the same validations as `AiRoute`. `family_route_entries` passes it to `Ai::Route`, and **Choose our own** copies the server's levels.
- With one household, the row's switch and list save to the server's list and return to that row, and Server AI hides "Models for each feature".
- **Losing the last model stops the feature.** Today, when a household removes its own last model or key, the feature goes back to the server's models. Set `off` instead in `AiFamilyRoute.prune_empty!` and `replace_list`, except on routes that follow chat, and update the two tests that expect today's behaviour. **Use the server's models** is the way back.
- `replace_list` recreates every entry, so carry each model's thinking level over when the list is reordered.
- Remove the route's `turn_off` action and button, since the feature's switch (7d) stops it. Keep the `off` column: deleting a household's last model still sets it, shown as "No model left" with both ways out.
- Replace `keys#index` with a visible "Our limit, keys and models" section on AI features. Its key, limit and model actions stay and redirect to that section. A reached limit shows at the top of the page.
- `families#index` becomes the Household limits section on Server AI, for super admins with more than one household, or whenever a limit is already set (`ai_households_listed?`), so a limit in force is never invisible. `families#update` stays.
- Bring `Family#only_household?` down from 8b. Put the one-household rule in `Settings::Ai::HouseholdChoicesHelper#household_choices_shown?` and use it for the rows and that section. It only hides controls; controllers still accept a family admin's save, so a page left open during the changeover works.
- `AiEndpoint#takes_family_key_from?` refuses a household key when the admin also manages the server and the provider has a key. Drop that condition, so an admin running several households can add a key just for theirs. Remove the unused `set_on_endpoint` text and update `keys_controller_test`.
- **Add a model** uses the same `_model_picker` through a new household action, scoped to `Current.family.ai_endpoint_credentials`, with the household's own key. It never uses the server's key or another household's. It replaces today's `datalist`, which phones support poorly.
- Add the wording for one household, for sharing, and for the Self-hosting sign-up section.

### 7d #6517 `feat/ai-features-consent`: switches, rules and setup
- **Switches.** Rows get a `DS::Toggle` that saves at once with `auto-submit-form`, both ways. Remove the confirmation. The row says what the feature does and what it sends (`Ai::Routes.sends_for`) and names each provider while it's off, and names them while it's on. Name every provider in the list, not just the first, because a failover can send data to any of them. Turning off hides the feature's settings and keeps their values.
- **Agreement needed.** When consent is `:outdated`, the switch stays on, the row says it's paused and what's new, and **Allow** agrees again. This covers new kinds of data, as today. A new provider doesn't ask.
- **Make "on" mean on**, for `categorize` and `detect_merchants`:
  - `turn_on_ai_features!` adds a rule at the end of the household's rules when none has that AI action, and the row says so beforehand. "Turn on all" does too, and so does choosing AI during onboarding, whose text must say it. `rules.create!` without a position already adds it last. Check and create under the family's lock, so two admins can't add it twice.
  - If the rule is inactive or later deleted, the row says "No active rule uses this", once, with **Add rule** or **Turn on rule**. Never switch on a rule someone turned off.
  - Turning the feature off leaves the rule alone. The upgrade migration adds no rules.
- **What can run.** A feature with no usable model (`Ai::Availability` `not_configured` or `capability_missing`) has no switch while it's off. If it's already on, the switch stays, so consent can always be withdrawn. When none can run, the setup steps start with "Add a language model".
- **Documents** gets its own switch, which works the same way. "Turn on all" covers the AI features page only.
- **Setup steps** show above the rows until done: add a language model, choose features (none pre-selected), turn on AI for yourself. Each is derived from current state. After adding a provider, return here.
- **Members** stay below the rows. Preferences gets the read-only list. Onboarding's "Built-in AI" links a server manager here when no provider exists.

### 7e #6518 `feat/ai-shadow-embedding-retention`
- Household counts come from `family_documents` by status (`ready`, `processing`, `unreadable`), never from `VectorStore::Pgvector.summary`, which counts every household.
- Older copies, re-indexing and kept files go on the Documents page. The comparison switch and results go in the Categories row. The comparison model and rate go in that feature's row on Server AI.

### 8a #6532 `feat/ai-health`: status in AI settings, monitoring in System health
- **AI settings.** Remove AI health from the menu. Reuse `Ai::Health`, `Ai::FeatureStatus` and `Ai::ProbeJob` to put state on the AI features rows, Server AI rows, provider page and Documents page. **Run check** on Documents calls `Ai::ProbeJob.perform_later(store: true)`.
- At the top of Server AI: the number of problems, one line linking to System health when `shared/_ai_worker_health_warning` would show, **Run checks** (`health#create`), and live results.
- `Ai::ProbeJob` refreshes the whole page today, which could clear a limit someone is typing. Send each result to its own row instead, as `KeyProbeJob` does.
- **System health.** Add an `ai` tab to `Admin::SystemHealthController#show`, in place of today's redirect from `?tab=ai`.
  - Move `_workers`, `_rates`, `_configuration` and `_diagnostics` there from `settings/ai/health`. `_models`, `_document_store` and `_features` are replaced by the state on each row, and `_agreement` moves beside the comparison model on Server AI. `/settings/ai/health` keeps only `create`, for **Run checks**.
  - Load the tab in a lazy Turbo frame, as `hosted_usage` does, so its queries run only when it's opened.
  - Let anyone who `manages_instance_settings?` open the page, with only the AI tab, and show them the menu link. Every other tab and action stays behind `require_super_admin!`. `DS::Tabs` renders hidden tabs too, so don't build the others, or load their data, for that person.
- After a provider is saved, queue `Ai::ProbeJob` for its routed models. The form says this sends a small test request, which a paid provider charges for.
- The stopped-feature banner links to that feature.

### 8b #6547 `feat/ai-usage`: costs beside health
- Add this month's cost to each AI features row and the total to the top line, from `LlmUsage::Breakdown` and `Ai::Spend`. Count a reached limit among the problems from 8a. Local models say "No price", never $0.
- Server AI's top line gets the server's total. Provider rows already show their spend.
- `usage#show` stays as Usage history: out of the menu, opening on this month to match the limits. Limits count the month in UTC and this page uses the app's time zone, so use `Ai::Spend.month_start` for both. `/settings/llm_usage` and the two rule confirmations still point to it.
- **Prompts.** `prompts#show` takes one feature at a time (`/settings/ai/prompts/categories`), with its version menu and text both visible, in place of today's collapsed sections. `/settings/ai_prompts` goes to AI features.
- Store the household's version under a `versions` key in `families.ai_prompt_overrides`, beside the existing `dropped` key, so there's no migration. Allow and check that key in `validate_ai_prompt_overrides_schema`, or every save of the household fails. `Ai::Prompt` picks in this order: the household's version (`own` means its own text), the route entry's prompt, automatic. Text saved before versions existed counts as `own`. The editor starts from the version in use.

### New 8c `feat/automatic-categories`: panels on Categories and Merchants
Its own PR, because it changes non-AI pages. Family admins only.
- **Categories panel:** your rules, learned from your history (`bayes_categorize`), and AI, in the household's real rule order.
- **Merchants panel:** fill in from similar transactions (`fill_similar_merchants`), AI, and find websites and logos (today's enhance action).
- The AI line has the same switch as AI features and a link to its settings there, so options exist once. While it's off, it says what it would send. Without a provider it reads "AI: not set up".
- Reuse `Family#classifier_rules`, `set_classifier_rule_active!` and `add_classifier_rule!`.
- Remove Classifier from the menu. `/settings/classifier` stays as "Tune how Sure learns", because **Find best settings** tunes the classifier and matcher together.

### New 8d `feat/connected-agents`
- Rename the MCP page, keep `/settings/mcp`, and show it to everyone except guests. `Settings::McpController` has no role check today, so add one. Label the address "MCP address", so searching settings for "MCP" still finds it, and open **How to connect** when nothing is connected. Tokens already act only as the signed-in user.
- Show the URL, how to connect, and each connection with its access in plain words and Revoke. Onboarding's "Bring your own AI agent" links here. An agent that answers Sure's own chat is the opposite direction, and is switched on in the Chat row.
- Read-only access and an activity log need new behaviour. File them as issues, along with working Qdrant support if there isn't one already; #4283 covers the scope.

### Translations, docs and tooling
- Update #6444, #6445, #6521, #6529, #6566 and #6613 in place: drop removed keys, keep strings whose English is unchanged, translate the rest. Add one translations PR for 8c and 8d.
- `docs/ai-plumbing` #6567: rewrite page names and setup steps, send readers to AI settings to fix a setting and to System health for workers, tracing and bug reports, add the wording map, replace screenshots.

## Tests

- Menu links and page access for guest, member, family admin, sole-household manager and super admin.
- Turning on Categories with no rule, an active rule and an inactive rule; then a new transaction reaches `AutoCategorizeJob`.
- Checklist for each missing step, and for an admin who can't manage the server.
- Every row of the customisation table, as a family admin on a shared server and as the admin of a server's only household.
- The one-household rule: each condition alone brings the controls back (second household, `ai.yml`, an existing own choice). A demo household doesn't count as a second.
- The changeover: with one household, set models, then add a second. The first household's resolved models and keys are identical before and after, its controls appear, the new household has everything off, and going back to one keeps own choices visible.
- Health on settings: a down provider shows on its own row, on every feature that depends on it, and in the count at the top; Run checks updates the page.
- "Use chat's models": on by default after adding a provider; changing chat's list changes what the feature runs on; a model that can't do the job is skipped; off and on again restores the list.
- Thinking reaches the provider for chat and for other features on OpenAI, Anthropic, Ollama and llama.cpp: default sends nothing, off turns it off, and a refused level is retried once without it. After a failover, the next model gets its own level.
- With "Use chat's models" on, the row shows no model names and no thinking menu.
- Deleting a feature's own last model stops it and never sends its data to chat's provider.
- A household with its own chat models and the switch on uses its own chat models, not the server's.
- A config file or the old variables give the same models for every feature as before.
- No page or string in the AI settings says "Cloud" or "Local", and a feature's row names each provider, and whether it's an outside service, before it's turned on.
- System tests at 375 px for AI features and Server AI: no sideways scroll, tips open by tap, and models can be moved and removed from the ⋮ menu.
- Every row of the "Set up" table, as a server manager and as a family admin who isn't one.
- Documents for each store: the database, OpenAI on the server's key, OpenAI on a household's key, Qdrant and none. Each shows only its own fields, and says correctly what is sent.
- A household admin never sees another household's document counts, a bucket name or a key. The "Keep" tips name the right storage for local disk, S3, R2, other S3 services and Google.
- Prompts: automatic picks For Claude, Standard or Simple by provider; a household's version beats a config file's; its own text beats both; the Merchants choice reaches websites and logos.
- Agents: Hermes, OpenClaw and an unlisted one each get only their own chat header. An OpenClaw agent saved before this keeps the same session key. Two agents fail over in the server's order. Saving chat's models doesn't drop its agents. A server with only an agent can chat.
- Model list: a custom address, OpenRouter's own-key list, a server with no key, Anthropic, and an agent. A 401, a timeout and a bad answer each fall back to typing. A household's list uses only its own key, and no key reaches the logs.
- A model in the catalogue is added with its abilities and prices. An unknown one asks for them.
- Add provider: typing part of a provider's name or of a model it brings leaves only the matches, and **Not listed?** stays. On a phone, the keyboard doesn't open by itself.
- Presets: every file in `config/ai/presets` appears in the picker, and one without `default_routes` ends with chat working after **Use for chat**.
- Settings are never hidden: extend the architecture test so no form control in `app/views/settings/ai` sits inside a `DS::Disclosure`.
- Costs beside health: row costs add up to the page total and to Usage history for the same month; a reached limit appears as a problem at the top; members never see costs.
- Opening Server AI, or another System health tab, runs no rates or worker queries.
- The boundary: System health's AI tab has no form control except **Copy**, and no AI settings page shows queues, workers or tracing. Someone who manages the server but isn't a super admin gets only the AI tab, and other tabs and actions refuse them.
- Read-only pages under `AI_CONFIG` and under the old variables.
- Extend `test/architecture/ai_settings_views_test.rb`: no household view or string says "endpoint" or "route", and ability names appear only in the own-model form and list.
- Upgrades: a server set up on the hosting page with Jev for categories and OpenAI for chat runs the same models afterwards. So does one whose configuration digest hasn't changed.
- A Jev-only server can categorise. Adding only an OpenAI key gives every feature a working model.
- A household that removes its own last model or key stops that feature, and never falls back to the server's.
- Consent: a feature whose provider is gone can still be turned off; one that would send more is paused until **Allow**; changing chat's provider doesn't pause anything, and every row then names the new provider. A row names every provider in its list, including the ones used only on failover.
- Type a limit, then change Thinking and let a check finish: the limit is still there.
- Two admins turning on Categories together add one rule.
- Every control on AI features and Server AI has a different accessible name.
