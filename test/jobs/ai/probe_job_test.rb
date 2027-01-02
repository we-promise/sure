require "test_helper"
require "turbo/broadcastable/test_helper"

class Ai::ProbeJobTest < ActiveSupport::TestCase
  # turbo-rails adds this only once Action Cable has loaded, which a test run alone may not do.
  include Turbo::Broadcastable::TestHelper
  include ActiveJob::TestHelper

  setup { @gpu = Ai::Config.current.model("gpu", "qwen3-8b") }

  test "without arguments it queues one job per model in use, and one for the document store" do
    assert_enqueued_jobs(5, only: Ai::ProbeJob) { Ai::ProbeJob.perform_now }

    arguments = enqueued_jobs.map { _1["arguments"] }
    assert_includes arguments, [ "embed", "nomic-embed-text" ]
    assert_includes arguments, [ "jev", "jev-latest" ], "a comparison model is in use too"
    assert_not_includes arguments, [ "gpu", "qwen3-8b" ], "no feature uses it"
    assert_equal 1, arguments.count { _1.last.is_a?(Hash) }
  end

  test "it stores the checks with the worker that ran them, and open pages reload" do
    Ai::Health::Probe.any_instance.stubs(:call).returns({ chat: passing })

    broadcasts = capture_turbo_stream_broadcasts(Ai::ProbeJob::STREAM) { check_gpu }

    report = Ai::Health::Report.for_model(@gpu)
    assert report.up?
    assert_equal Ai::Health::Worker.identity, report.worker
    # The page loads the results itself, in its reader's language, and nothing being typed is cleared.
    assert_equal [ "replace", "ai_results" ], broadcasts.sole.then { [ _1["action"], _1["target"] ] }
    assert_includes broadcasts.sole.to_html, Rails.application.routes.url_helpers.settings_ai_health_path
  end

  test "a model checked under a minute ago isn't checked again" do
    Ai::Health::Probe.any_instance.expects(:call).twice.returns({ chat: passing })

    freeze_time
    2.times { check_gpu }
    travel 61.seconds
    check_gpu
  end

  test "a changed way of checking is checked at once" do
    Ai::Health::Probe.any_instance.expects(:call).twice.returns({ chat: passing })
    check_gpu

    ai_endpoints(:gpu).update!(probe_check: "chat")
    Ai::Config.expire
    check_gpu
  end

  test "saving the provider that keeps the documents checks its store" do
    Ai::Health::DocumentStore.stubs(:openai_endpoint).returns(ai_endpoint(name: "openai"))

    assert_enqueued_with(job: Ai::ProbeJob, args: [ { store: true } ]) { Ai::ProbeJob.perform_later_for_endpoint("openai") }
    clear_enqueued_jobs
    Ai::ProbeJob.perform_later_for_endpoint("gpu")
    assert(enqueued_jobs.none? { _1["arguments"].last.is_a?(Hash) })
  end

  test "a job that waited while another checked the model sends nothing" do
    Ai::Health::Probe.any_instance.expects(:call).never
    Ai::SharedState.stubs(:claim).with { Ai::Health::Report.store(@gpu, results: { chat: passing }) || true }.returns(nil)

    check_gpu
  end

  test "a second job for a model whose check is still running sends nothing, and the model can be checked once it's done" do
    calls = 0
    Ai::Health::Probe.any_instance.stubs(:call).with do
      calls += 1
      check_gpu if calls == 1   # another worker's job, while this check runs
      true
    end.returns({ chat: passing })

    freeze_time
    check_gpu
    assert_equal 1, calls
    travel 61.seconds
    check_gpu
    assert_equal 2, calls
  end

  test "checks are kept for a day, and look old after five minutes" do
    Ai::Health::Probe.any_instance.stubs(:call).returns({ chat: passing })
    check_gpu

    assert_not Ai::Health::Report.for_model(@gpu).stale?
    travel 6.minutes
    assert Ai::Health::Report.for_model(@gpu).stale?
    travel 24.hours
    assert_nil Ai::Health::Report.for_model(@gpu)
  end

  test "a model that can't be reached is marked down for production's calls too" do
    stub_request(:any, /gpu\.local/).to_raise(Errno::ECONNREFUSED)

    check_gpu

    assert Ai::DownMarks.down?(Ai::Route.new(feature: :categorize, model: @gpu))
    assert_equal :unreachable, Ai::Health::Report.for_model(@gpu).reachability.failure_code
  end

  test "a model its server doesn't list isn't marked down" do
    gpu = @gpu.with(endpoint: @gpu.endpoint.with(probe_check: :models), capabilities: [])
    Ai::Config.any_instance.stubs(:model).returns(gpu)
    stub_request(:get, "http://gpu.local:8080/v1/models").to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: [ { id: "other" } ] }.to_json)

    check_gpu

    assert_equal :model_not_available, Ai::Health::Report.for_model(gpu).reachability.failure_code
    assert_not Ai::DownMarks.down?(Ai::Route.new(feature: :categorize, model: gpu))
  end

  test "a gateway's automatic model, which another model answers, is up and isn't marked down" do
    gpu = @gpu.with(name: "openrouter/auto", endpoint: @gpu.endpoint.with(probe_check: :chat), capabilities: %i[streaming])
    Ai::Config.any_instance.stubs(:model).returns(gpu)
    stub_request(:post, "http://gpu.local:8080/v1/chat/completions").to_return(status: 200, headers: { "Content-Type" => "application/json" },
      body: { id: "c", model: "vendor/picked", choices: [ { index: 0, finish_reason: "stop", message: { role: "assistant", content: "OK" } } ] }.to_json)

    check_gpu

    report = Ai::Health::Report.for_model(gpu)
    assert_equal :other_model, report.reachability.failure_code
    assert report.up?
    assert_not Ai::DownMarks.down?(Ai::Route.new(feature: :categorize, model: gpu))
  end

  test "a busy local model host isn't a failing check: the job runs again in a few seconds" do
    Ai::Transport::Compatible.any_instance.stubs(:probe).raises(Ai::Error::Busy, "full")

    freeze_time do
      assert_enqueued_jobs(1, only: Ai::ProbeJob) { check_gpu }
      assert_includes 5..15, Time.iso8601(enqueued_jobs.sole["scheduled_at"]) - Time.current
    end
    assert_nil Ai::Health::Report.for_model(@gpu), "nothing stored until the checks run"
  end

  test "a model removed since the job was queued is skipped" do
    assert_nothing_raised { Ai::ProbeJob.perform_now("gone", "model") }
  end

  test "the document store's check is stored for the store in use only" do
    VectorStore::Pgvector.stubs(:available?).returns(false)

    Ai::ProbeJob.perform_now(store: true)

    assert_equal :extension_not_available, Ai::Health::DocumentStore.last_check[:result].failure_code
    use_ai_routes(vector_store_backend: :openai)
    assert_nil Ai::Health::DocumentStore.last_check
  end

  test "OpenAI's document store check is dropped once its endpoint changes" do
    use_ai_routes(vector_store_backend: :openai)
    endpoint = ai_endpoint(name: "openai")
    Ai::Health::DocumentStore.stubs(:openai_endpoint).returns(endpoint)
    Ai::Health::DocumentStore.any_instance.stubs(:call).returns(passing)
    Ai::ProbeJob.perform_now(store: true)
    assert Ai::Health::DocumentStore.last_check[:result].passing?

    [ { api_key: "sk-replacement" }, { extra_headers: { "X-Org" => "1" } }, { server_key_headers: { "X-Org" => "1" } } ].each do |change|
      Ai::Health::DocumentStore.stubs(:openai_endpoint).returns(endpoint.with(**change))
      assert_nil Ai::Health::DocumentStore.last_check, change.keys.first
    end
  end

  test "a job on an AI queue runs inside the capsule; a job on any other queue doesn't" do
    seen = []
    job = Class.new(ApplicationJob) { define_method(:perform) { seen << [ queue_name, Ai::Capsule.inside? ] } }

    (Ai::Routes.ai_queues + %w[high_priority default]).each { job.set(queue: _1).perform_now }

    assert_equal Ai::Routes.ai_queues.map { [ _1, true ] } + [ [ "high_priority", false ], [ "default", false ] ], seen
    assert_raises(Ai::Capsule::Violation) { Ai::Capsule.check! }
    assert_nil Ai::Capsule.outside { Ai::Capsule.check! }
  end

  test "a model call in a job outside the AI queues raises in development and test, and is logged in production" do
    transport = Ai::Transport::Compatible.new(ai_endpoint)
    job = Class.new(ApplicationJob) do
      define_method(:perform) { |outside = false| outside ? Ai::Capsule.outside { transport.send(:attempt) { :sent } } : transport.send(:attempt) { :sent } }
    end

    error = assert_raises(Ai::Capsule::Violation) { job.set(queue: "default").perform_now }
    assert_includes error.message, "Ai::Routes.queue_for"
    assert_equal :sent, job.set(queue: Ai::Routes::QUEUES.fetch(:prompt)).perform_now
    assert_equal :sent, job.set(queue: "default").perform_now(true), "evals and the console opt out"
    assert_equal :sent, transport.send(:attempt) { :sent }, "a call outside any job isn't blocked"

    Rails.env.stubs(:local?).returns(false)
    Rails.logger.expects(:warn).with(includes("outside the AI queues"))
    assert_equal :sent, job.set(queue: "default").perform_now
  end

  test "threads a job starts are inside too, and the mark is restored after a raise" do
    assert with_ai_capsule { Thread.new { Ai::Capsule.inside? }.value }
    assert_raises(RuntimeError) { with_ai_capsule { raise "boom" } }
    assert_not Ai::Capsule.inside?
  end

  test "delete_if deletes a key in Sidekiq's Redis only while it holds the value" do
    Ai::SharedState.store = Ai::SharedState::RedisStore.new
    key = "ai/test/#{SecureRandom.hex(4)}"
    Ai::SharedState.write(key, 7, expires_in: 5.seconds)

    Ai::SharedState.delete_if(key, 8)
    assert_equal 7, Ai::SharedState.read(key)
    Ai::SharedState.delete_if(key, 7)
    assert_nil Ai::SharedState.read(key)
  ensure
    Ai::SharedState.delete(key)
  end

  test "shared state is JSON in Sidekiq's Redis, and every value must expire" do
    Ai::SharedState.store = Ai::SharedState::RedisStore.new
    key = "ai/test/#{SecureRandom.hex(4)}"

    Ai::SharedState.write(key, { "codes" => [ 1 ] }, expires_in: 0.5.seconds)

    assert_equal({ "codes" => [ 1 ] }, Ai::SharedState.read(key))
    assert_includes 1..500, Sidekiq.redis { _1.call("PTTL", key) }
    assert_raises(ArgumentError) { Ai::SharedState.write(key, [ 1 ], expires_in: nil) }
  ensure
    Ai::SharedState.delete(key)
  end

  private
    def check_gpu = Ai::ProbeJob.perform_now("gpu", "qwen3-8b")

    def passing = Ai::Health::Result.new(status: :passing, latency_ms: 12)
end
