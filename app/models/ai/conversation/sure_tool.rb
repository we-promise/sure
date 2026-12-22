# One of Sure's assistant functions (Assistant::Function) as a RubyLLM tool. It never raises:
# Assistant::FunctionToolCaller turns failures into results, because RubyLLM leaves a round whose
# tool raised open and runs that call again on the next turn. The result goes out as JSON text:
# a Hash would be HTML-escaped on the way (crmne/ruby_llm#1832).
class Ai::Conversation::SureTool < RubyLLM::Tool
  attr_reader :function, :provider_options

  def self.wrap(functions)
    caller = Assistant::FunctionToolCaller.new(functions)
    functions.map { new(_1, caller:) }
  end

  def initialize(function, caller:, provider_options: {})
    @function = function
    @caller = caller
    @provider_options = provider_options
  end

  def name = function.name
  def description = function.description
  def parameters_schema = function.params_schema

  # The tool as one protocol declares it: `strict_options` (Ai::Transport::RubyLlmAdapter::STRICT_TOOL_OPTIONS)
  # apply when the function's schema is strict.
  def for_protocol(strict_options)
    self.class.new(function, caller: @caller, provider_options: function.strict_mode? ? strict_options.to_h : {})
  end

  # A running tool finishes after a Stop, so its own AI requests (a PDF it reads) are out of the
  # turn's cutoff, which its thread would otherwise inherit; and they use their own first route,
  # so they don't carry the chat's failover either.
  def execute(**arguments)
    Ai::Transport::Cutoff.during(nil) do
      Ai::CallContext.moved_from(nil) { JSON.generate(@caller.call(name, arguments.deep_stringify_keys)) }
    end
  end
end
