require "test_helper"

class Ai::Health::RatesTest < ActiveSupport::TestCase
  ai_capsule!
  GPU = "http://gpu.local:8080/v1/chat/completions".freeze
  OPENAI = "https://api.openai.com/v1/responses".freeze

  setup do
    @family = families(:dylan_family)
    LlmUsage.delete_all
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    Ai::Transport::Base.any_instance.stubs(:retry_delay).returns(0)
    stub_request(:post, OPENAI).to_return(json(id: "r", model: "gpt-4.1-mini", status: "completed", usage: { input_tokens: 1, output_tokens: 1 },
      output: [ { type: "message", id: "m", role: "assistant", status: "completed", content: [ { type: "output_text", text: merchants, annotations: [] } ] } ]))
  end

  test "a call another model took over because the first was down counts as failed over" do
    stub_request(:post, GPU).to_raise(Errno::ECONNREFUSED)

    run_generation

    assert_equal [ 1, 0, 1, 0 ], counts(row("openai"))
    assert_equal 100, row("openai").then { _1.percent(_1.failed_over) }
    assert_equal "gpu/qwen3-8b", LlmUsage.find_by!(provider: "openai").metadata["failed_over_from"]
  end

  test "an answer that couldn't be used counts against the model that gave it" do
    stub_request(:post, GPU).to_return(stream("not json"))

    run_generation

    assert_equal [ 1, 1, 0, 0 ], counts(row("gpu"))
    assert_equal [ 1, 0, 0, 1 ], counts(row("openai"))
  end

  test "an answer of the wrong shape was billed, so its row stays succeeded, and is still counted" do
    stub_request(:post, GPU).to_return(stream({ merchants: "none" }.to_json))

    run_generation

    assert_equal [ 1, 1, 0, 0 ], counts(row("gpu"))
    assert_equal [ "succeeded" ], LlmUsage.where(provider: "gpu").pluck(:status).uniq
  end

  test "an unusable answer on the last route is counted too" do
    use_ai_routes(detect_merchants: %w[gpu/qwen3-8b])
    stub_request(:post, GPU).to_return(stream("not json"))

    run_generation

    assert_equal [ 1, 1, 0, 0 ], counts(row("gpu"))
  end

  test "calls on a household's key, cancelled calls and older calls aren't counted" do
    usage(family_key: true)
    usage(status: "cancelled")
    usage(created_at: 8.days.ago)
    usage(call_id: nil)
    assert_empty Ai::Health::Rates.rows

    call_id = SecureRandom.uuid
    usage(call_id:, status: "failed")
    usage(call_id:)
    assert_equal 1, Ai::Health::Rates.rows.sole.calls, "a call's retries are one call"
  end

  test "indexing documents and searching them are one feature" do
    usage(operation: "embed", model: "nomic")
    usage(operation: "search_documents", model: "nomic")

    assert_equal [ [ :embed, 2 ] ], Ai::Health::Rates.rows.map { [ _1.feature, _1.calls ] }
  end

  private
    def run_generation
      AiTestGeneration.new(transactions: [ { id: "t0", name: "A" } ], family: @family).call
    end

    def row(provider) = Ai::Health::Rates.rows.find { _1.endpoint == provider }

    def counts(row) = [ row.calls, row.unusable, row.failed_over, row.escalated ]

    def usage(**attributes)
      LlmUsage.create!(family: @family, provider: "gpu", model: "qwen3-8b", operation: "categorize", call_id: SecureRandom.uuid, **attributes)
    end

    def merchants = { merchants: [ { transaction_id: "t0", business_name: "A", business_url: "a.test" } ] }.to_json

    # A local model's answers are streamed.
    def stream(content)
      chunks = [ { choices: [ { index: 0, delta: { role: "assistant", content: }, finish_reason: "stop" } ] },
                 { choices: [], usage: { prompt_tokens: 1, completion_tokens: 1 } } ]
      { status: 200, headers: { "Content-Type" => "text/event-stream" },
        body: chunks.map { "data: #{{ id: "c", model: "qwen3-8b", **_1 }.to_json}\n\n" }.join + "data: [DONE]\n\n" }
    end

    def json(body) = { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
end
