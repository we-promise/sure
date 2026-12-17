# Nested params as the [name, value] pairs of hidden fields that submit them
# again, e.g. { q: { tags: ["a"] } } as [["q[tags][]", "a"]].
module UI::Account::HiddenParamFields
  private
    def flatten_params(value, prefix = nil)
      case value
      when Hash
        value.flat_map { |key, nested| flatten_params(nested, prefix ? "#{prefix}[#{key}]" : key.to_s) }
      when Array
        value.flat_map { |nested| flatten_params(nested, "#{prefix}[]") }
      else
        [ [ prefix, value.to_s ] ]
      end
    end
end
