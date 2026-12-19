# PR 7a eval follow-up: fail mostly-errored eval runs and choose the eval prompt (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) (CI gates, §19 items 2c,
7b and 8a) and [`pr-7a-config-tables.md`](pr-7a-config-tables.md).
**Status** (2026-12-10): PR #6356, in stack #6292. Branch `fix/eval-6330-follow-up`, on top of #6294 7a
(`feat/ai-config-tables`) in stack #6292. Follow-up to #6330, which added the merchant enhancement
eval. The `ai-live` label is #6350, a sub-issue of #6277.

## Outcome

An eval run says whether it measured the model or measured an outage. It runs the prompt the
installed route runs, or the one asked for.

Testing #6096 with #6330's eval on Kilo's free models showed four gaps:

1. A run where the endpoint failed scored as a low accuracy. The first run timed out on all 92
   samples and reported 0%. A free model whose provider failed every request did the same.
2. A sample the model gave no answer for records only "no answer for this sample", so a reader
   can't tell an answer in the wrong shape from an empty reply.
3. The eval picks the prompt with `Ai::LegacyEnvConfig.prompt_for`. On a gateway, that's always
   the `_simple` variant, so measuring a default prompt there meant patching the method.
4. `evals:ci_regression` compares against the last completed run in the database. CI starts with
   an empty database, so the comparison has never run there.

Separately, `ai-live.yml` skips its eval step without a word when there is no
`OPENAI_ACCESS_TOKEN`, and its label didn't exist (#6350).

## Done when

- [x] A run where more than half the samples failed with an outage error (the
      `Ai::DownMarks::FAILOVER` classes: timeout, 5xx, 429, unreachable, bad key, no credit,
      missing model; or the feature unavailable) is saved as failed with its metrics, and
      `evals:run` and `evals:ci_regression` exit 1 as an infrastructure failure. It names the most
      common error class and message. A model's own wrong, invalid or missing answers still score
      as accuracy.
- [x] Each errored sample keeps its error class next to the message.
- [x] A sample with no answer says how much of its batch the model answered.
- [x] The eval runs the installed route's prompt for the feature, or `EVAL_PROMPT` when set. An
      `EVAL_PROMPT` that names no folder in `app/prompts` stops the run before any request.
- [x] `evals:ci_regression` compares against `EVAL_BASELINE` when set.
- [x] Without the key, `ai-live.yml` warns and posts "Evals skipped" as the PR comment.
- [x] The AI pipeline guide covers eval prompts, outages, baselines and a live run through a
      gateway, with `OPENAI_REQUEST_TIMEOUT` for slow free models.

## Design

```mermaid
flowchart LR
  D["Eval::Dataset"] --> R["Eval::Runners::*"]
  R -->|"batch"| G["Eval::GenerationClient"]
  G -->|"EVAL_PROMPT, else installed route's prompt, else prompt_for"| P["route prompt"]
  P --> GEN["Ai::Generations::*"]
  GEN -->|"answers"| RES["Eval::Result"]
  GEN -->|"Ai::Error::*"| ERR["errored result: class + message"]
  GEN -->|"no answer"| NA["errored result: reply summary"]
  RES --> M["metrics"]
  ERR --> M
  NA --> M
  M --> C{"outage errors > 50%?"}
  C -->|"yes"| F["infrastructure failure, exit 1"]
  C -->|"no"| T{"accuracy vs threshold and EVAL_BASELINE"}
```

### Code

| Change | Where |
|---|---|
| Error class on each errored result; outage share in metrics | runners' `record_batch_errors`, `Eval::Metrics::Base` |
| Infrastructure-failure check, shared by both tasks | `lib/tasks/evals.rake` |
| Batch answered count for samples with no answer | `Eval::Runners::Base#no_answer_error` |
| Prompt choice | `Eval::GenerationClient#ai_config` |
| `EVAL_BASELINE` | `evals:ci_regression` |
| "evals skipped" | `.github/workflows/ai-live.yml` |
| Evals section | `docs/llm-guides/ai-pipeline.md` |

## Calls

- **Cut-off: more than half the samples.** A free model that drops a batch now and then still
  gets a score, and an endpoint that's down doesn't. Open: @josh-sanders may change it.
- **Outage classes come from `Ai::DownMarks::FAILOVER`**, the errors that mark a route down in
  production. Health checks (8a) and evals then agree on what "down" means.
- **The installed route's prompt, not the endpoint's variant.** 7b makes route prompts editable.
  An eval should then measure the prompt production would run, and `EVAL_PROMPT` measures a
  candidate.
- **`EVAL_BASELINE` stays out of `ai-evals.yml`.** The recorded gate's thresholds are already
  the recorded accuracy less one sample, so a 5-point baseline there could never fire. It's for
  live runs: a prompt change compared against trunk's measured accuracy.
- **No raw reply for a sample with no answer.** `Ai::Generation` returns only the coerced value,
  so the reply would mean changing the plumbing for an eval message. How much of the batch was
  answered tells the two cases apart: none means the whole answer was unusable or empty, some
  means the model left samples out.

## Known limits

- Recordings are still matched by method and URL, so the recorded gate can't see a prompt
  change. Prompt PRs need the `ai-live` label (#6350) or a hand run.
- #6079 lists the AI features with no eval yet.
