require "test_helper"

class Ai::RouteTest < ActiveSupport::TestCase
  test "a model is free only when every kind of token is, and an embedding only has input" do
    assert_not route(:chat, input: 0, output: 0).paid?
    assert route(:chat, input: 0, output: 0, cache_read: 0.1).paid?
    assert route(:chat, input: 0, output: 1).paid?
    assert route(:chat).paid?, "no known price"

    assert_not route(:embed, input: 0, output: 1).paid?
    assert route(:embed, input: 0.1).paid?
  end

  private
    def route(feature, **prices) = Ai::Route.new(feature:, model: ai_model(name: "house-model", prices:))
end
