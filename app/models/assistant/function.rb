class Assistant::Function
  class << self
    def name
      raise NotImplementedError, "Subclasses must implement the name class method"
    end

    def description
      raise NotImplementedError, "Subclasses must implement the description class method"
    end

    # Declares the tool's effect as MCP tool annotations (ToolAnnotations,
    # 2025-03-26 and 2025-06-18 schemas), which clients use to decide which
    # calls need the user's confirmation:
    #   :read_only   changes nothing
    #   :additive    only adds records
    #   :destructive may overwrite or remove existing data
    # idempotent: repeating the call with the same arguments changes nothing
    # more. Every tool works on the family's own data, so none is open-world.
    def annotate(effect, idempotent: false)
      hints =
        case effect
        when :read_only then { readOnlyHint: true }
        when :additive then { readOnlyHint: false, destructiveHint: false, idempotentHint: idempotent }
        when :destructive then { readOnlyHint: false, destructiveHint: true, idempotentHint: idempotent }
        else raise ArgumentError, "unknown tool effect: #{effect.inspect}"
        end

      self.annotations = hints.merge(openWorldHint: false).freeze
    end
  end

  class_attribute :annotations, instance_writer: false

  # The AI feature (a key in Ai::Routes::MATRIX) a tool calls a model for, if any. A tool that
  # sets one is listed only while that feature is available, so chat and MCP clients never see a
  # tool that can't work by setup.
  class_attribute :ai_feature, instance_accessor: false

  MAX_PAGE_SIZE = 100

  def initialize(user)
    @user = user
  end

  def call(params = {})
    raise NotImplementedError, "Subclasses must implement the call method"
  end

  # Failure result when this caller may not make the call, or nil when it may.
  # Ai::ToolJob rechecks it before a second caller joins a running job.
  def validation_error(params) = nil

  def name
    self.class.name
  end

  def description
    self.class.description
  end

  def params_schema
    build_schema
  end

  # (preferred) when in strict mode, the schema needs to include all properties in required array
  def strict_mode?
    true
  end

  def to_definition
    {
      name: name,
      description: description,
      params_schema: params_schema,
      strict: strict_mode?
    }
  end

  private
    attr_reader :user

    def build_schema(properties: {}, required: [])
      {
        type: "object",
        properties: prune_empty_enums(properties),
        required: required,
        additionalProperties: false
      }
    end

    # Enum values are built from user data (account names, tags, merchants, etc.)
    # and can be empty for a new family. An empty enum is invalid JSON Schema and
    # strict providers (e.g. xAI) reject the entire request, so drop the
    # constraint and fall back to a plain string.
    def prune_empty_enums(node)
      case node
      when Hash
        pruned = {}
        dropped_enum = false

        node.each do |key, value|
          # Enum members are literal values, not subschemas; keep them verbatim
          if key.to_sym == :enum && value.is_a?(Array)
            if value.empty?
              dropped_enum = true
            else
              pruned[key] = value
            end
            next
          end

          pruned[key] = prune_empty_enums(value)
        end

        if dropped_enum && !pruned.key?(:type) && !pruned.key?("type")
          pruned[:type] = "string"
        end

        pruned
      when Array
        node.map { |item| prune_empty_enums(item) }
      else
        node
      end
    end

    # Still used by update_tag, which identifies tags by name. Tag lists are
    # small; the large data-driven enums (accounts, categories, merchants)
    # are gone from schemas in favor of exact-name params.
    def family_tag_names
      @family_tag_names ||= family.tags.pluck(:name)
    end

    # Shared page-size clamp for paginated tools declaring a page_size param.
    def resolved_page_size(params)
      return self.class.default_page_size if params["page_size"].blank?

      params["page_size"].to_i.clamp(1, MAX_PAGE_SIZE)
    end

    # Pagy raises on zero, negative or non-numeric pages; normalize anything
    # invalid to the first page instead of failing the call.
    def resolved_page(params)
      page = params["page"].to_i
      page.positive? ? page : 1
    end

    # Ids of the accounts the user can open (owned or shared, hidden ones
    # included), e.g. to tell whether a transfer's other side may be named.
    # Read on every call: one instance serves a whole chat response, and a
    # share can be revoked between its tool calls.
    def accessible_account_ids
      user.accessible_account_ids
    end

    def family
      user.family
    end

    # The entry's name as this user may read it (Entry#name_for). A tool that
    # names many entries reads accessible_account_ids once and passes it in.
    def entry_name(entry, accessible = accessible_account_ids)
      entry&.name_for(accessible)
    end

    # A recurring series' name as this user may read it
    # (RecurringTransaction#display_name). Only a series named after a
    # transfer's other side reads account access.
    def series_name(series)
      series&.display_name(series.named_account && accessible_account_ids)
    end

    # Totals in the family currency leave out an amount whose currency has no
    # stored rate. Merged into a result that carries such totals, so the model
    # does not present a partial total as the whole one. `currencies` are those
    # the totals convert; empty when all of them have a rate.
    #
    # Only for totals that read the stored rates themselves. Where the total was
    # worked out from rates loaded earlier, pass what it left out to
    # #left_out_currencies: a rate can be stored in between.
    def missing_exchange_rates(currencies)
      left_out_currencies(ExchangeRate.currencies_without_rate(currencies, to: family.currency))
    end

    def left_out_currencies(currencies, key: :missing_exchange_rates, figures: "totals")
      return {} if currencies.empty?

      {
        key => {
          currencies: currencies.uniq.sort,
          note: "No exchange rate to #{family.currency} is stored for these currencies, so the #{figures} leave out every amount in them. Tell the user the #{figures} are incomplete; do not treat the missing amounts as zero."
        }
      }
    end

    def valid_uuid?(str)
      UuidFormat.valid?(str)
    end

    # To save tokens, we provide the AI metadata about the series and a flat
    # array of raw numeric values it can infer dates from. Currency is stated
    # once here instead of formatting every value; the system prompt's
    # formatting rules cover rendering. Values round to the currency's own
    # precision (BTC carries 8 decimals, OMR 3), never a flat 2.
    def to_ai_time_series(series)
      currency = series.values.first&.trend&.current&.currency
      precision = currency&.default_precision || 2

      {
        start_date: series.start_date,
        end_date: series.end_date,
        interval: series.interval,
        currency: currency&.iso_code,
        values: series.values.map { |v| v.trend.current.amount.round(precision).to_f }
      }.compact
    end
end
