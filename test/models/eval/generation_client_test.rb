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
end
