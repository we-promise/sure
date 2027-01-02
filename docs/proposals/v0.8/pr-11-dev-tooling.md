# PR 11: the developer tools set AI up the way the docs say (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §17 (the `ai-live` job that
replaces `llm-evals.yml`), §18 (the old variables are deprecated) and §19 item 11.
**Status** (2026-12-18): built as draft #6605 (stack #6573), on PR 10 (`docs/ai-plumbing`, #6567), branch
`chore/ai-dev-tooling-config`.

## Context

PR 10 moved the docs to the settings pages and the AI config file. The developer tools did not move
with them:

- **The end-to-end tests** (`test/e2e/ai/`, `AiE2eHelper`) set `OPENAI_*`, `EMBEDDING_*`,
  `LLM_PROVIDER` and `JEV_*`. They test the path the docs now call deprecated, and they will break
  when those variables are removed.
- **The evals.** `Eval::ProviderFactory` finds the install's endpoint only if its name starts with
  `openai`, which is what the old variables name it. The CI eval jobs (`ai-evals.yml`,
  `ai-live.yml`) set `OPENAI_*`.
- **`llm-evals.yml` never runs.** On every `v*` tag it checks `api.openai.com` with the
  `OPENAI_ACCESS_TOKEN` secret, which is a Vercel AI Gateway key. The check fails and the job
  skips (run 49677922491, v2026.12.15-alpha). §17 says it becomes the same job as `ai-live`.

The developer guides themselves (`development.md`, `testing.md`, `architecture.md`, the
preservation map, the `evals:smoke_test` hint) are fixed on PR 10, since they are the
developer-facing half of "the docs say how AI is set up now" (call by @josh-sanders, 2026-12-18).

## What changes

```mermaid
flowchart LR
  subgraph Before
    E1["OPENAI_* / JEV_* / EMBEDDING_*"] --> L1["Ai::LegacyEnvConfig"] --> T1[("ai_* tables")]
  end
  subgraph After
    F["test/support/ai_configs/{e2e,evals}/*.yml<br/>keys as ${VAR}"] -->|"AI_CONFIG"| C["Ai::ConfigFile.boot!<br/>(ai:installed_config)"] --> T2[("ai_* tables")]
    T2 --> P["Eval::ProviderFactory<br/>endpoint that lists EVAL_MODEL,<br/>else the only one"]
  end
```

1. **End-to-end tests load AI config files.**
   - `test/support/ai_configs/e2e/` has `kilo.yml`, `jev.yml` (Jev categorizes, Kilo its shadow),
     `jev_shadow.yml` (Kilo categorizes, Jev shadows every run through `ai_shadow_rates`) and
     `cohere.yml` (Cohere embeds into pgvector).
   - Each was checked against `ai:export_config` of the variables it replaces.
   - `with_live_ai(setup)` sets `AI_CONFIG` and runs `Ai::ConfigFile.boot!`. Keys come from
     `${KILO_API_KEY}`, `${JEV_LIVE_API_KEY}` and `${COHERE_LIVE_API_KEY}`, so the workflow's
     secrets don't change.
   - A config file can't leave out an optional header. So with `KILO_ORG_ID` set, the helper
     copies the file with Kilo's organization header added.
   - One test, `with_legacy_live_ai`, still categorizes through the deprecated variables while
     upgraded installs use them.
2. **Evals take any endpoint name.** `Eval::ProviderFactory` uses the installed compatible endpoint
   that lists the run's model. Failing that it takes the only compatible endpoint, then the
   `openai…` one the old variables create.
3. **Workflows.**
   - `ai-evals.yml` loads `evals/kilo.yml` or `evals/openai.yml` per matrix entry.
   - `ai-live.yml` loads `evals/vercel.yml`, with `AI_KEY_VERCEL` from the existing secret, and
     now also runs on `v*` tags.
   - `llm-evals.yml` is deleted.
4. **Docs follow.** `ai-pipeline.md`'s CI, end-to-end and evals paragraphs, and the preservation
   map.

## Verification

- The recorded gate, run as CI runs it, on a fresh database, with the new files:
  - `categorization_golden_v1_light`: 96.0%;
  - `merchant_detection_golden_v1`: 94.44%;
  - `merchant_enhancement_golden_v1` (native OpenAI): 93.48%.

  These are the recorded accuracies.
- `vercel.yml` loads, and the factory resolves `openai/gpt-4.1-mini` to it.
- `test/models/eval` passes, with two new factory tests.
- `test/e2e/ai/ai_e2e_helper_test.rb` checks offline that every setup file loads, and that the
  organization header is added.
- The `AI_E2E=1` run of `test/e2e/ai`, the full suite, and RuboCop.

## Done when

No developer tool sets AI up through the deprecated variables, except the one test that keeps that
path covered. The release-tag live evals run instead of skipping.
