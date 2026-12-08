# Langfuse

Sure can send AI traces and evaluation results to a self-hosted Langfuse server that supports [v4 ingestion](https://langfuse.com/docs/compatibility).

## Configuration

Create a project in your Langfuse instance and set all three variables in Sure's environment:

```dotenv
LANGFUSE_PUBLIC_KEY=your_public_key
LANGFUSE_SECRET_KEY=your_secret_key
LANGFUSE_HOST=https://langfuse.example.test
```

With the supplied Docker Compose examples, set these values in `.env` and recreate the web and worker containers. Langfuse stays off until all three values are present.

## Trace contents

* Chat responses
* Categorization and merchant detection/enrichment
* Bill suggestions and PDF processing
* Family document searches

Each call records the prompt, model, response, and token usage when available.

## Viewing traces

After starting the app with the variables set, visit your Langfuse dashboard to see observations grouped under `openai.*`, `anthropic.*`, and `search_family_files` traces. Chat roots and their generations carry the same session ID and hashed user ID.

## Langfuse v4

Sure uses the native Ruby OpenTelemetry SDK and OTLP exporter. Sure sends completed observations to `/api/public/otel/v1/traces` with `x-langfuse-ingestion-version: 4`. Request and response data live on the root observation, with operation-specific data on its children. No separate trace input/output is written.

Observations are buffered in memory and exported in batches. The exporter retries transient failures; failed batches and overflowing buffers can lose observations. Normal process exit flushes pending observations with a 30-second timeout. Forced termination can lose buffered data. Tracing failures are reported through OpenTelemetry logging and do not change LLM results.

`evals:langfuse:run_experiment` writes one root observation per dataset item, with experiment identity, input, expected output, actual output, and item metadata. Scores reference that observation through `/api/public/scores`. Dataset CRUD and pagination remain unchanged. Experiment observations are flushed once per batch of up to 25 items before their scores are submitted. Export failures mark the batch as failed and skip its scores. Provider calls made in evaluation batches retain their separate operational traces; their token costs are not assigned to individual experiment items.
