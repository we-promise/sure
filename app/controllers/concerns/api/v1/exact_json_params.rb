# frozen_string_literal: true

# Ruby's JSON parser reads a number with a fraction or an exponent as a Float,
# which keeps about 15 significant digits, so an amount of 10000000000000.0001
# reaches params as 10000000000000.0 before any validation can see it. For
# endpoints that store amounts, exact_json_param reads the request body again
# with those numbers as BigDecimal. Other bodies are used as Rails parsed them:
# their numbers arrive as strings and lose nothing.
module Api::V1::ExactJsonParams
  extend ActiveSupport::Concern

  private

    # params[key], with JSON numbers as sent. A JSON body without a top-level
    # `key` was wrapped into one by wrap_parameters, so the fields Rails wrapped
    # are read from the top level of the body instead.
    def exact_json_param(key)
      value = params[key]
      body = exact_json_body
      return value unless body.is_a?(Hash)

      exact = if body.key?(key.to_s)
        body[key.to_s]
      elsif value.is_a?(ActionController::Parameters)
        body.slice(*value.keys)
      else
        value
      end
      exact.is_a?(Hash) ? ActionController::Parameters.new(exact) : exact
    end

    def exact_json_body
      return @exact_json_body if defined?(@exact_json_body)

      @exact_json_body = if request.media_type == Mime[:json].to_s
        JSON.parse(request.raw_post, decimal_class: BigDecimal)
      end
    rescue JSON::ParserError
      @exact_json_body = nil
    end
end
