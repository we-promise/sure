# PR 10: the docs say how AI is set up now (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §19 item 10 ("Docs that ship with the work"),
§4 (configuration) and §18 (breaking changes).
**Status** (2026-12-17): built as draft #6567 (`docs/ai-plumbing`, on `chore/pin-ruby-llm` #6559). The docs site and
wiki are #6568, the Render templates #6569, both under #6277. Full suite green.

## Context

The AI plumbing (#4440, stack #6530) moved AI setup from environment variables to the settings pages and the AI config
file. Each layer updated the docs it touched, so the docs now disagree with each other.

- **`docs/hosting/ai.md`** (1,989 lines) describes the new pages in some sections. Its quickstart, Ollama, providers,
  troubleshooting, vector store and cost sections still teach `OPENAI_*` and `LLM_*`, which are deprecated. Some
  statements are wrong:
  - "Sure uses a single provider for all operations", with a made-up `CHAT_PROVIDER` example.
  - "There is no setting for OCR yet", but OCR models now have their own settings.
  - Trace names such as `openai.chat_response`.
  - Page names such as "Settings → AI endpoints": the sidebar says **Instance AI → Endpoints**.
- **`compose.example.ai.yml`** sets the deprecated variables, so anyone using it gets read-only AI settings pages.
- **docs.sure.am** (`we-promise/docs`), the **wiki** and the **Render templates** (`we-promise/sure-render-templates`)
  describe the setup from before the redesign.

The redesign (§19, "Docs that ship with the work") asks for:

- an upgrade page per release
- the contributor guide
- tables generated from the code and checked in CI
- release notes

The upgrade page and the generated presets table were "Not decided"; the calls below decide them.

**Calls by @josh-sanders (2026-12-17):**

- The compose examples mount a fully commented AI config file, with `AI_CONFIG` left off.
- The docs site and Render templates each get an issue for now. They're separate repos, where the author has read access only.
- This PR adds the upgrade page and the presets table. There's no jobs table: it would be three rows, and they're
  already in the guide.
- The old variables "go in a later release", with no release named.

**Outcome:** a self-hoster reading any of Sure's own docs sets up AI from the settings pages or the AI config file. The
old variables appear only in one reference table and on the upgrade page.

## Where it goes

- **Branch** `docs/ai-plumbing` on `chore/pin-ruby-llm` (#6559), worktree `~/src/sure-ai-10`, draft PR linked at the
  top of the stack (#6530).
- **Plan document** `docs/proposals/v0.8/pr-10-docs.md` in `~/src/sure-proposal-7a`, pushed to #4440, linked from the PR.
- Only docs, examples, one rake task and its test. No app behaviour changes.

## Done when

- [ ] Every AI setup in `docs/` starts from the settings pages, the AI config file or a preset, never from a variable.
- [ ] The old variables are in one reference table (each one and what replaced it) and on the upgrade page.
- [ ] `compose.example.ai.yml` mounts a fully commented AI config file. The AI settings pages stay editable, and every
      field and setting is in the file, with instructions saying what uncommenting each part does.
- [ ] Uncommenting the whole file gives a valid configuration, and CI fails when a field is missing from it.
- [ ] An install already using the AI compose keeps its setup and household settings after the upgrade.
- [ ] One upgrade page lists this release's AI breaking changes and what to do about each.
- [ ] The presets table is generated from `config/ai/presets`, and CI fails when it's stale.
- [ ] No link or anchor into a changed doc is broken, in the repo or the app.
- [ ] Issues on #6277 list what docs.sure.am, the wiki and the Render templates must change.

## Steps

### 0. Plan document and redesign (`~/src/sure-proposal-7a`, pushed to #4440)
- Write `pr-10-docs.md`.
- In the redesign's §19, the upgrade page and presets table move from "Still open" to PR 10, and the jobs table is
  dropped.

### 1. `docs/hosting/ai.md`: rewritten around the pages
Keep the path and the anchors that others link to: `#external-ai-assistant`, `#openclaw-gateway-example` and
`#where-ai-jobs-run-sidekiq-lanes`. Keep the accurate text that's already there: consent, lanes, the config file,
households, usage, tracing, PDF import and documents. New order:

1. **What AI does in Sure.** Features (from the routing table) and the three setups: no AI, the settings pages, the AI
   config file.
2. **Quickstart.** A cloud key in **Instance AI → Endpoints**, using a preset (OpenAI or Anthropic). Then routes, then
   **AI features**, then the member's own switch.
3. **Local models.**
   - Ollama, llama.cpp and LM Studio presets, and `host.docker.internal`.
   - The AI compose's file.
   - Context window as the model's or route entry's `context_window`; Ollama's `num_ctx` warning kept.
   - Timeouts as the endpoint's timeout and the **Options** turn timeout and tool rounds, keeping the sizing formula
     in those terms.
4. **Providers.**
   - The generated presets table (step 4).
   - Notes for each provider in page and config-file terms: Gemini, OpenRouter, Anthropic gateways (Bedrock and
     Vertex), Jev, extra headers.
   - Model recommendations kept, with today's date on them.
5. **Routes, failover and households.** The existing text, plus failover at the start of a turn and the "switched from"
   line.
6. **The AI config file.** The existing section, plus the export.
7. **Documents, PDF import (OCR now configurable), the external assistant.** Each starts from the pages or the file.
8. **Where AI jobs run.** `LLM_MAX_ITEMS_PER_CALL` becomes the model's batch size, and so on.
9. **Tracing, usage and costs.** Real trace names. The made-up "hybrid" example goes.
10. **Troubleshooting.** Rewritten around **AI health** and its check results, replacing "set `OPENAI_MODEL`" fixes.
11. **Deprecated environment variables.**
    - One table: each variable and the field it became, from `Ai::LegacyEnvConfig` and redesign §4.5.
    - How to leave it (`ai:export_config`), and "removed in a later release".
    - `OPENAI_EXTRA_HEADERS` with `{session_id}` stays, because `openai_test.rb` checks for it.
- The "Upgrading:" paragraphs move to the upgrade page (step 3), leaving a link behind.

### 2. The AI compose mounts a fully commented AI config file (call by @josh-sanders, 2026-12-17)
The settings pages keep working, and a sysadmin or agent sees the file's whole structure in place.

- **Why `AI_CONFIG` stays commented out.**
  - Sure reads the file only when `AI_CONFIG` points at it.
  - A file of only comments, with `AI_CONFIG` set, stops the worker at startup ("the file must be a mapping").
  - A file that did load would own every instance AI value and delete every endpoint not in it.
  - So the mount is live but inert, and turning the file on is one deliberate step.
- **`config/ai.example.yml` becomes the commented reference**, shipped as the release asset `ai.example.yml`. It's the
  one copy, so the in-repo example and the compose file can't drift. Every line is commented, in two kinds:
  - `# ` lines are configuration: each endpoint field (`Ai::Config::Endpoint`), each model field, each route field
    (`ROUTE_FIELDS`) and each setting (`Structure::SETTINGS`). Each has an example value and a one-line meaning.
  - `## ` lines are instructions for a person or a coding agent. They say what happens when a line is uncommented,
    and match what the loader does:
    - At the top: nothing in this file is read until `AI_CONFIG` is set on the worker that runs the AI capsules.
    - Once it's set, the file owns every instance AI value, and the AI settings pages become read-only with "Set by
      the AI config file".
    - Any endpoint or model not in the file is deleted at the next worker start, with the household keys, household
      models and household route entries on it. Debug logs records how many. To keep what the pages set up, start
      from `bin/rails ai:export_config` instead.
    - A file that doesn't load stops the worker and names the line: a YAML error, an unknown key, a route naming a
      model no endpoint lists, or a `${VAR}` that isn't set. The configuration already in the database stays.
    - Changes take effect when the AI workers restart. Household settings (AI features, our routes, keys) are never
      in this file.
    - For each section, what uncommenting it changes. For example: uncommenting `routes: chat:` replaces chat's whole
      route.
  - The sections, in order:
    1. A cloud endpoint from a preset with `${VAR}` keys.
    2. The AI compose's Ollama, with `http://ollama:11434/v1`, `llama3.1:8b` and `mxbai-embed-large` (1024).
    3. The OpenClaw agent, `${OPENCLAW_GATEWAY_TOKEN}`.
    4. Routes for every feature.
    5. Settings, including today's AI compose tuning as values to copy (`ai_max_tool_rounds: 2`,
       `ai_response_timeout: 1200`).
  - Where endpoint names repeat what the old variables created (`embed`, `external_assistant`, the OpenAI-compatible
    one), they're the same, so moving over keeps household data.
- **`compose.example.ai.yml`:**
  - The worker mounts `./ai.example.yml` read-only at `/rails/config/ai.yml`. `AI_CONFIG: /rails/config/ai.yml` sits
    beside it, commented, with one line saying what uncommenting it does.
  - The AI variables and their long timeout comments go, so the pages are editable.
  - With `--profile local-ai`, Ollama is added on **Instance AI → Endpoints** with the Ollama preset and URL
    `http://ollama:11434/v1`, or by uncommenting the file's Ollama section and `AI_CONFIG`. The guide gives both.
- **`compose.example.yml`:**
  - Its commented `./ai.yml` mount and `AI_CONFIG` point at the same `ai.example.yml`.
  - It keeps its deprecated variables: removing them would lose an install whose setup has only ever been in `.env`.
- **Test, `test/architecture/ai_config_example_test.rb`:**
  - The example as shipped has no configuration line (everything is commented), and every `##` instruction line is
    left alone.
  - Removing one `# ` from each configuration line, with the file's `${VAR}`s stubbed, gives a file
    `Ai::ConfigFile.parse` loads.
  - The uncommented file names every endpoint, model and route field and every setting, so a new field fails the test
    until it's documented. The list comes from the value objects, as `ai_config_fields_test` does.
- **Release and CI:**
  - `publish.yml` checks out and attaches the new file with the other compose files.
  - `release_workflow_test.rb` gains the file if it lists the assets.
  - `docker.md` and `pipelock.md` download it too.
  - The `backup-e2e` and `pipelock` compose checks gain the file if they start the worker.
- **`test/architecture/compose_examples_test.rb`:**
  - The AI example as shipped is unconfigured, with the pages editable.
  - With the file's Ollama and OpenClaw sections and `AI_CONFIG` uncommented, the current tests still pass: chat on
    Ollama directly, cloud calls through Pipelock, and OpenClaw in a session per chat.
  - `compose.example.yml` keeps its tests.

### 3. Upgrade page
- **New `docs/releases/upgrades/next.md`**, with a short `README.md` index. The maintainer renames `next.md` to the
  release's version when it ships, which the PR description says.
- It lists each AI breaking change the stack makes, and what an operator or family admin does about it. The source is
  redesign §18 as built, plus the notes now in `ai.md`:
  - **Configuration source:** the old variables are deprecated, with the export.
  - **Variables no longer read.**
  - **Queues and capsules:** a custom `sidekiq.yml`, and draining the old job classes.
  - **Consent:** households review the AI features page.
  - **Shadow rate:** now the instance's.
  - **Renamed usage operations.**
  - **Moved pages,** with redirects for one release.
  - **Chat storage migrations:** stop the workers and back up first.
  - **The API's `model` parameter** is ignored.
  - **Documents:** chunks tables by vector size, and the `VECTOR_STORE_PROVIDER=openai` note.
  - **The AI compose no longer sets AI variables:**
    1. Start the new release once with your old `compose.ai.yml`, so an AI worker saves its variables into the
       database.
    2. Then switch to the new compose file. The worker finds no variables and hands that setup to the settings pages
       (`Ai::ConfigLoader.adopt!`).
    3. Swapping both at once loses a setup that only lived in the variables.
- Linked from `docker.md` "How to update your app", `ai.md` and the README.

### 4. Generated presets table
- `bin/rails ai:presets_doc` writes a table between `<!-- ai:presets_doc -->` markers in `ai.md`. It has one row per
  preset, with columns for name, key, protocol, location, default URL, listed models and default routes.
- Built by `Ai::Preset.doc_table`, on the same pattern as `Ai::Routes.doc_table` and `ai:routes_doc` in
  `lib/tasks/ai.rake`.
- A test beside the routing table's (`test/architecture/ai_routing_matrix_test.rb`) fails with "regenerate it:
  bin/rails ai:presets_doc" when the table is stale.

### 5. Other docs and examples in the repo
- **`.env.example`, `.env.local.example`, `.env.test.example`:**
  - Settings pages and `AI_CONFIG` first.
  - The deprecated block stays, under one heading.
  - "Self-Hosting settings page" becomes the right page.
- **`docker.md`:** the AI section downloads the file, plus a "Set up AI" step that links the quickstart.
- **`hetzner.md`:** the `OPENAI_ACCESS_TOKEN` line becomes a pointer to the quickstart.
- **`langfuse.md`:** real trace names.
- **`mcp.md`, `pipelock.md`:** stale page names only.
- **`providers/plaid.md`:** it anchors on the compose file's `OPENAI_ACCESS_TOKEN` line; reword it.
- **README:** the Render table's "prompts for the OpenAI token" line is fixed, and the upgrade page is linked.
- **Helm:**
  - A short "AI configuration" section in `charts/sure/README.md`: a ConfigMap holding `ai.yml`, mounted with
    `worker.extraVolumes` and `worker.extraVolumeMounts`, plus `AI_CONFIG` in `rails.extraEnv`, with keys from a Secret.
  - The `values.yaml` comment on `OPENAI_ACCESS_TOKEN` says it's deprecated.
  - One CHANGELOG line.
  - No template changes.
- **`docs/llm-guides/ai-pipeline.md`:** the redesign asks for "add a feature, add a preset, add a capability, add a
  feature to consent".
  - Features, consent and configuration fields are covered.
  - Add short "Adding a preset" (a YAML file, `doc_table`, the presets test) and "Adding a capability" sections.
- **Release notes:** the redesign's list of what users see goes in the PR description, for the maintainer who writes
  the release notes.

### 6. Issues for what this PR can't change (sub-issues of #6277)
- **docs.sure.am and the wiki:**
  - Pages: `llm-support.mdx`, the AI parts of `self-hosting.mdx` (Jev variables, the AI status tab, timeouts, extra
    headers, the AI compose), `self-hosting-render.mdx`, `guides/app-features/settings.mdx`, `assistant-sidebar.mdx`,
    `insights.mdx`, `providers/jev.mdx`, `guide.mdx` and `quickstart.mdx`, and the knowledge base. On the wiki, "AI
    and your financial data".
  - Each says what to change, and to follow `ai.md` once the release ships.
  - Lists the Mintlify bot's open PRs on those pages, such as #1392, #1481 and #1508, which describe states in between.
- **Render templates:**
  - Simple AI's `VECTOR_STORE_PROVIDER` and `EMBEDDING_*` are ignored under the settings pages, so it should set up
    documents on **Instance AI → Documents** instead.
  - External AI's `EXTERNAL_ASSISTANT_URL` puts the install on the deprecated variables, with read-only pages, so it
    should mount an AI config file or use the pages.
  - `optional-integrations.md` describes v0.7.5.
- **Nothing to do:** `sure-hass` passes `OPENAI_ACCESS_TOKEN`, which keeps working, and the other we-promise repos have
  no AI setup.

## Tests and checks
- `bin/rails test` in full. The ones that matter most are `compose_examples_test`, `ai_routing_matrix_test` with the
  presets check, `openai_test` (the docs check), `release_workflow_test` and `config_file_test`.
- `docker compose -f compose.example.ai.yml config -q`, which CI also runs. Podman isn't in the toolbox, so nothing
  starts locally.
- `bin/rails ai:presets_doc` and `ai:routes_doc` change nothing on a second run.
- A small link checker in the scratchpad checks every relative link and `#anchor` into a changed doc, across `docs/`,
  the README, the compose files, `app/` and `config/locales`.
- The new file loads in the test environment through `Ai::ConfigFile.parse` (covered by the compose test).
- RuboCop on the rake task, `Ai::Preset` and the tests. Brakeman. erb_lint doesn't apply (no views).
- `rails-editor-review` on the diff. The docs read once more against the code:
  - every page name against `config/locales/views/settings/en.yml`
  - every setting against `Ai::Config::Structure`

## Known limits
- docs.sure.am, the wiki and the Render templates stay out of date until their issues are done, after the release.
- `next.md` needs renaming at release, by hand.
- An install that swaps the compose file in the same step as the upgrade loses a setup that only lived in its
  variables. The upgrade page and the compose file's comment both say to upgrade first.
- A new AI compose install no longer chats on Ollama the moment it starts. It needs one step: add the endpoint on the
  pages, or uncomment the file.
