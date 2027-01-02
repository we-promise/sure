require "test_helper"

class Assistant::FunctionToolCallerTest < ActiveSupport::TestCase
  # Minimal stub function that echoes back whatever args it receives.
  class EchoFunction < Assistant::Function
    def self.name = "echo"
    def self.description = "Echoes the received arguments"
    def call(params = {}) = params
  end

  setup do
    @caller = Assistant::FunctionToolCaller.new([ EchoFunction.new(nil) ])
  end

  test "forwards the arguments to the function and returns its result" do
    assert_equal({ "foo" => "bar" }, @caller.call("echo", { "foo" => "bar" }))
  end

  test "an unknown tool returns an error result instead of raising" do
    result = @caller.call("does_not_exist", {})

    assert_equal "Unknown tool: does_not_exist", result[:error]
    assert_includes result[:hint], "provided list"
  end

  test "missing records return an error result steering a corrected retry, without the query" do
    result = Assistant::FunctionToolCaller.new([ NotFoundFunction.new(nil) ]).call("not_found", {})

    assert_includes result[:hint], "retry once"
    assert_not_includes result.to_s, "Couldn't find"
  end

  test "date and argument errors return an error result with a format hint" do
    result = Assistant::FunctionToolCaller.new([ BadDateFunction.new(nil) ]).call("bad_date", {})

    assert_includes result[:hint], "YYYY-MM-DD"
  end

  test "unexpected failures return a do-not-retry error result" do
    result = Assistant::FunctionToolCaller.new([ ExplodingFunction.new(nil) ]).call("exploding", {})

    assert_equal "exploding failed unexpectedly", result[:error]
    assert_includes result[:hint], "Do not retry"
  end

  class NotFoundFunction < Assistant::Function
    def self.name = "not_found"
    def self.description = "Always raises RecordNotFound"
    def call(params = {}) = raise(ActiveRecord::RecordNotFound, "Couldn't find Account")
  end

  class BadDateFunction < Assistant::Function
    def self.name = "bad_date"
    def self.description = "Always raises a date parse error"
    def call(params = {}) = Date.parse("not-a-date")
  end

  class ExplodingFunction < Assistant::Function
    def self.name = "exploding"
    def self.description = "Always raises an unexpected error"
    def call(params = {}) = raise(NoMethodError, "boom")
  end
end
