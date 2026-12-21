require "test_helper"
require "ruby_llm/test_helper"

class Eval::GenerationClientTest < ActiveSupport::TestCase
  include RubyLLM::TestHelper

  setup do
    @user = users(:family_admin)
    @client = Eval::GenerationClient.new(endpoint: ai_endpoint(name: "gpu", base_url: "http://gpu.local:8080/v1", location: :local), model: "qwen3-8b")
  end

  test "a chat eval records the tools the model picks without running them, and saves no chat" do
    stub_replies tool_call(:get_accounts)
    functions = Assistant.function_classes(@user).map { _1.new(@user) }
    Assistant::Function::GetAccounts.any_instance.expects(:call).never
    Chat.any_instance.expects(:save!).never
    Message.any_instance.expects(:save!).never

    response = @client.chat("How many accounts do I have?", instructions: "Help.", functions:)

    assert_equal [ { "name" => "get_accounts", "params" => {} } ], response.data.function_calls
  end

  test "a chat eval returns the text the model answers with" do
    stub_replies "You have two accounts."

    assert_equal "You have two accounts.", @client.chat("How many?", instructions: "Help.", functions: []).data.text
  end

  test "a chat eval's usage isn't counted for the family" do
    stub_replies "Hello."

    assert_no_difference -> { LlmUsage.where(family: @user.family).count } do
      @client.chat("Hi", instructions: "Help.", functions: [])
    end
  end

  test "runs the installed route's prompt, the feature's default when the route names none" do
    assert_nil eval_prompt, "the custom server's _simple variant replaced the installed route's default"
  end

  test "runs the endpoint's variant when no route is installed for the feature" do
    use_ai_routes(enhance_merchants: [])

    assert_equal "enhance_merchants_simple", eval_prompt
  end

  test "EVAL_PROMPT is refused on a Jev endpoint, which uses no prompt" do
    jev = ai_endpoint(name: "jev", protocol: :jev, base_url: "https://jev.example.test", location: :cloud)

    with_env_overrides("EVAL_PROMPT" => "categorize_transactions_simple") do
      assert_raises(ArgumentError) { Eval::GenerationClient.new(endpoint: jev, model: "jev-1") }
    end
  end

  test "EVAL_PROMPT names the prompt folder to measure, and must name one" do
    with_env_overrides("EVAL_PROMPT" => "enhance_merchants_anthropic") do
      assert_equal "enhance_merchants_anthropic", eval_prompt
    end

    with_env_overrides("EVAL_PROMPT" => "enhance_merchants_v9") do
      error = assert_raises(ArgumentError) { eval_prompt }
      assert_match "enhance_merchants_v9", error.message
    end
  end

  test "remembers the items a call never sent, when the endpoint failed part-way through the batch" do
    result = Ai::Result.new(value: { merchants: [ { merchant_id: "1", business_url: "netflix.com" } ] }, remaining: [ { id: 2, name: "Lidl" } ])
    Ai::Generations::EnhanceMerchants.any_instance.stubs(:call).returns(result)

    response = @client.enhance_provider_merchants(merchants: [ { id: 1, name: "Netflix" }, { id: 2, name: "Lidl" } ])

    assert_equal [ "1" ], response.data.map(&:merchant_id)
    assert_equal [ "2" ], @client.unreached_ids
  end

  private
    def eval_prompt = @client.ai_config(:enhance_merchants).routes_for(:enhance_merchants).first.prompt
end
