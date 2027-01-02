# What a provider's strict mode refuses in a JSON schema, left out before the schema is sent. The
# answer is still checked against the full schema (Ai::Schema.coerce), so dropping a constraint
# only loosens what the provider enforces. A preset names its dialect (Ai::Preset).
#
# - cohere: no nullable objects (`type: [object, null]` becomes `object`) and no integer
#   `minimum` or `maximum`.
module Ai::Schema::Dialect
  module_function

  def apply(schema, dialect)
    case dialect&.to_sym
    when nil then schema
    when :cohere then cohere(schema)
    else raise ArgumentError, "unknown schema dialect #{dialect.inspect}"
    end
  end

  def cohere(node)
    case node
    when Hash
      type = node[:type] || node["type"]
      types = Array(type).map(&:to_s)
      node = node.to_h { |key, value| [ key, cohere(value) ] }
      if types.include?("object") && types.include?("null")
        node[node.key?(:type) ? :type : "type"] = "object"
      end
      node = node.except(:minimum, :maximum, "minimum", "maximum") if types.include?("integer")
      node
    when Array then node.map { cohere(_1) }
    else node
    end
  end
end
