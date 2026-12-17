# frozen_string_literal: true

module RuboCop
  module Cop
    module Sure
      # Flags AI clients built outside the transports. A client built elsewhere skips what they add:
      # the proxy, timeouts, endpoint headers, error mapping, instrumentation and the local gate.
      #
      #   # bad
      #   OpenAI::Client.new(access_token: key)
      #   RubyLLM.chat(model: "gpt-4.1")
      #
      #   # good
      #   route.transport.generate(request)
      #
      # Faraday.new isn't flagged: nothing in the code tells an AI host from another provider's.
      class AiClientConstruction < Base
        MSG = "Call AI through a route's transport, not a client of your own. Only Ai::Transport builds " \
              "clients. See docs/llm-guides/ai-pipeline.md."

        def_node_matcher :ai_client?, <<~PATTERN
          {
            (send (const (const {nil? cbase} {:OpenAI :Anthropic}) :Client) :new ...)
            (send (const {nil? cbase} :RubyLLM) {:context :chat :embed :ocr} ...)
          }
        PATTERN

        def on_send(node)
          add_offense(node) if ai_client?(node)
        end
      end
    end
  end
end
