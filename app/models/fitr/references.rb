# Verified Islamweb references for Zakat al-Fitr, from
# config/fitr/references.yml. An entry is added only after its fatwa is read
# and approved in review. Loading fails on a malformed entry or any source
# outside islamweb.net.
class Fitr::References
  PATH = Rails.root.join("config/fitr/references.yml")
  SOURCE_HOST = "islamweb.net"
  REQUIRED_KEYS = %w[region hijri_year cash_permitted source_url reference_on supports].freeze
  OPTIONAL_KEYS = %w[food_type quantity_per_person unit cash_per_person currency].freeze

  class InvalidError < StandardError; end

  Entry = Data.define(:key, :region, :hijri_year, :food_type, :quantity_per_person, :unit,
                      :cash_per_person, :currency, :cash_permitted, :source_url, :reference_on, :supports) do
    def food? = !quantity_per_person.nil?
    def cash? = !cash_per_person.nil?
  end

  def self.load(path = PATH)
    new(YAML.safe_load_file(path, permitted_classes: [ Date ]) || {})
  end

  def self.default = @default ||= load

  def self.find(key) = default.find(key)

  def self.islamweb_url?(url)
    uri = URI.parse(url.to_s)
    host = uri.host.to_s.downcase
    uri.is_a?(URI::HTTPS) && (host == SOURCE_HOST || host.end_with?(".#{SOURCE_HOST}"))
  rescue URI::InvalidURIError
    false
  end

  def initialize(data)
    references = data.fetch("references", nil) || {}
    raise InvalidError, "references must be a mapping" unless references.is_a?(Hash)

    @entries = references.to_h { |key, attributes| [ key.to_s, build(key.to_s, attributes) ] }.freeze
  end

  def all = @entries.values

  def find(key) = @entries[key.to_s]

  # Only the region's own entries for that year; never another country's.
  def for(region:, hijri_year:)
    all.select { |entry| entry.region == region && entry.hijri_year == hijri_year }
  end

  def for_region(region)
    all.select { |entry| entry.region == region }.sort_by { |entry| -entry.hijri_year }
  end

  private
    def build(key, attributes)
      invalid!(key, "must be a mapping") unless attributes.is_a?(Hash)
      attributes = attributes.transform_keys(&:to_s)
      missing = REQUIRED_KEYS - attributes.keys
      invalid!(key, "missing #{missing.join(', ')}") if missing.any?
      unknown = attributes.keys - REQUIRED_KEYS - OPTIONAL_KEYS
      invalid!(key, "unknown #{unknown.join(', ')}") if unknown.any?

      entry = Entry.new(
        key: key,
        region: attributes["region"],
        hijri_year: attributes["hijri_year"],
        food_type: attributes["food_type"],
        quantity_per_person: decimal(key, attributes["quantity_per_person"]),
        unit: attributes["unit"],
        cash_per_person: decimal(key, attributes["cash_per_person"]),
        currency: attributes["currency"],
        cash_permitted: attributes["cash_permitted"],
        source_url: attributes["source_url"],
        reference_on: date(key, attributes["reference_on"]),
        supports: attributes["supports"]
      )
      validate!(entry)
      entry
    end

    def validate!(entry)
      key = entry.key
      invalid!(key, "unknown region") unless Fitr::Validations.known_region?(entry.region)
      invalid!(key, "hijri_year must be a positive integer") unless entry.hijri_year.is_a?(Integer) && entry.hijri_year.positive?
      invalid!(key, "needs a food quantity or a cash amount") unless entry.food? || entry.cash?
      if entry.food? || !entry.unit.nil?
        invalid!(key, "quantity_per_person must be positive") unless positive?(entry.quantity_per_person)
        invalid!(key, "unit must be one of #{Fitr::Units::ALL.join(', ')}") unless Fitr::Units::ALL.include?(entry.unit)
      end
      if entry.cash? || !entry.currency.nil?
        invalid!(key, "cash_per_person must be positive") unless positive?(entry.cash_per_person)
        invalid!(key, "unknown currency") unless Fitr::Validations.known_currency?(entry.currency)
      end
      invalid!(key, "cash_permitted must be true or false") unless [ true, false ].include?(entry.cash_permitted)
      invalid!(key, "source_url must be an https islamweb.net page") unless self.class.islamweb_url?(entry.source_url)
      invalid!(key, "supports must say what the fatwa supports") unless entry.supports.is_a?(String) && entry.supports.strip.present?
    end

    def positive?(value) = value.is_a?(BigDecimal) && value.finite? && value.positive?

    def decimal(key, value)
      return if value.nil?

      BigDecimal(value.to_s)
    rescue ArgumentError
      invalid!(key, "#{value.inspect} is not a number")
    end

    def date(key, value)
      return value if value.is_a?(Date)

      Date.iso8601(value.to_s)
    rescue Date::Error
      invalid!(key, "reference_on must be a date")
    end

    def invalid!(key, message)
      raise InvalidError, "#{key}: #{message}"
    end
end
