# Testing

Use Rails Minitest and fixtures for behavioral tests; do not introduce RSpec
behavioral tests or factories. RSpec/rswag is the explicit exception for
[OpenAPI documentation only](api-endpoint-consistency.md).

- Mirror `app/` under `test/` and name files `*_test.rb`.
- Keep fixtures small: normally two or three per model representing base cases.
  Create edge cases within the test that needs them. Use Rails helpers for large
  data sets, such as [`EntriesTestHelper`](../../test/support/entries_test_helper.rb).
- Write tests while implementing critical behavior. Prefer unit tests plus focused
  integration tests; use system tests sparingly for critical user flows.
- Test code paths that significantly increase confidence. Do not add tests merely
  to verify ActiveRecord's built-in persistence or duplicate another class's tests.
- Respect class boundaries: verify query outputs and that commands receive the
  correct arguments. Do not inspect another class's internal implementation.
- Use Mocha for stubs/mocks. Prefer `OpenStruct` for mock instances, or a small mock
  class for complex cases. Only mock what the test needs; do not stub return values
  that are irrelevant to the behavior under test.
- Use VCR for external API calls and existing cassettes in `test/vcr_cassettes/`.
  Keep credentials out of recordings; filters and shared setup live in
  [`test/test_helper.rb`](../../test/test_helper.rb).
- Don't synchronise threads, jobs or streams with a fixed `sleep`. Wait for the event the
  test depends on: a request arriving at a stub server, a row existing, a queue entry. Allow
  any deadline the test sets enough time for the work before it under a loaded parallel run.
  A `sleep 0.35` that passes alone fails when the full suite runs four workers.
- AI tests never call a model. The `ai_endpoints`, `ai_models` and `ai_routes` fixtures are
  every test's AI setup; `use_ai_routes` and `use_no_ai` change it for one test. `stub_ai`
  answers a feature's generations without HTTP, and a test that calls the plumbing directly
  opts in with `ai_capsule!`. Provider cassettes live under `test/vcr_cassettes/ai/`, recorded
  with `RECORD_CASSETTES=1`; `AI_LIVE=1` runs `test/models/ai/live/` against the providers. See
  the Tests sections of the [AI pipeline guide](ai-pipeline.md).
- `test/e2e/ai/` holds live end-to-end AI tests, skipped unless `AI_E2E=1`; see the
  [AI pipeline guide](ai-pipeline.md). They run on release tags, not in the PR suite.

For example, when testing an orchestrator, set the command expectation before
calling the subject, then check the subject's returned result:

```ruby
test "passes the result to the processor" do
  CustomEventProcessor.expects(:process_result).with(4).once

  assert_equal 4, ExampleClass.new.do_something
end
```

This illustrates a test boundary; it does not prescribe new classes. Follow existing
model/controller tests for real fixtures and API setup.

Use the commands and full [pre-PR checklist](development.md#before-opening-a-pull-request).
API changes also require the [post-commit consistency checklist](api-endpoint-consistency.md).
