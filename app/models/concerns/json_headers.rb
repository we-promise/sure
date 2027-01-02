# Request headers a person types as JSON: `json_headers :extra_headers` adds `extra_headers_json=`.
# Text that isn't a JSON object isn't saved, and is kept to be shown again and corrected.
module JsonHeaders
  extend ActiveSupport::Concern

  class_methods do
    def json_headers(*fields)
      fields.each do |field|
        define_method(:"#{field}_json=") { |text| assign_json_headers(field, text) }
        validate { errors.add(field, :invalid_json) if invalid_json_headers(field) }
      end
    end
  end

  # What was typed for `field`, when it isn't a JSON object.
  def invalid_json_headers(field) = @invalid_json_headers.to_h[field]

  private
    def assign_json_headers(field, text)
      headers = JSON.parse(text)
      return keep_invalid_json_headers(field, text) unless headers.is_a?(Hash)

      self[field] = headers.transform_values(&:to_s)
    rescue JSON::ParserError
      keep_invalid_json_headers(field, text)
    end

    def keep_invalid_json_headers(field, text)
      @invalid_json_headers = @invalid_json_headers.to_h.merge(field => text)
    end
end
