class Assistant::FunctionToolCaller
  attr_reader :functions

  def initialize(functions = [])
    @functions = functions
  end

  # Runs the function called `name` with `arguments` (string keys) and returns its result.
  # Tool failures come back as data instead of raising, so one bad call doesn't abort the turn
  # (and RubyLLM would run a call that raised again). The hint steers the model toward a single
  # corrected retry (the system prompt pairs it with a retry-once rule).
  def call(name, arguments)
    fn = functions.find { |f| f.name == name }

    if fn.nil?
      return {
        error: "Unknown tool: #{name}",
        hint: "Only call tools from the provided list."
      }
    end

    fn.call(arguments)
  rescue ActiveRecord::RecordNotFound => e
    Rails.logger.warn("Assistant tool #{name} raised #{e.class}: #{e.message}")

    # The raised message carries the scoped relation's full SQL, so returning
    # it verbatim handed any caller the access-control schema: the tables, the
    # owner/share join, the lot. MCP passes this straight through to an
    # external client, which needs only a guessed UUID to read it. The message
    # says nothing the caller can act on that the hint does not, and a
    # not-found is deliberately indistinguishable from a forbidden id.
    {
      error: "No such record, or it is not one you have access to",
      hint: "That record was not found. List valid options first (for example get_accounts or get_categories) and retry once with an exact match."
    }
  rescue Date::Error, ArgumentError, KeyError => e
    Rails.logger.warn("Assistant tool #{name} raised #{e.class}: #{e.message}")

    {
      error: e.message,
      hint: "Check argument formats (dates are YYYY-MM-DD) and retry once with corrected arguments."
    }
  rescue => e
    Rails.logger.error("Assistant tool #{name} failed: #{e.class}: #{e.message}")

    {
      error: "#{name} failed unexpectedly",
      hint: "Do not retry with the same arguments. Answer with the data you already have and note the gap."
    }
  end
end
