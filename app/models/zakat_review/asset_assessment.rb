class ZakatReview::AssetAssessment
  EXEMPT = %w[home personal operational rental].freeze
  NEEDS_FACTS = %w[restricted unknown].freeze
  CAPITAL_PURPOSES = %w[trade receivable].freeze
  Row = Struct.new(:id, :name, :kind, :currency, :balance, :rate, :share, :owned, :mature, :pending, :unknown,
    :classification, :acquired_on, :start_on, :matures_on, :valuation_on, :capital_source, :evidence, keyword_init: true)

  attr_reader :row, :issue

  def initialize(account:, input:, date:, balance:, rate:, calendar_confirmed:, funding: nil,
    funding_start: nil, holding_value: nil, acquired_on: nil)
    @account, @input, @date, @calendar_confirmed = account, input, date, calendar_confirmed
    @funding = funding
    @funding_start = funding_start
    @row = Row.new(id: account.id, name: account.name, kind: input.fetch("kind"), currency: account.currency,
      balance: holding_value || balance&.end_balance, rate: rate, valuation_on: balance&.date)
    @recorded_acquisition = acquired_on
    assess
  end

  private
    def assess
      case row.kind
      when *EXEMPT
        row.classification = :exempt
        apply_ownership(optional: true)
      when "debt"
        row.classification = :debt
        flag(:asset_credit) if row.balance&.negative?
      when "disposed"
        row.classification = :disposed
        flag(:asset_disposed) unless row.balance&.zero? && @input["value_confirmed"] == "1"
      when "specialized"
        flag(:asset_specialized, :religious_review)
      when *NEEDS_FACTS
        flag(:asset_access)
      when "trade", "receivable"
        assess_capital
      end
    end

    def assess_capital
      return unless apply_ownership
      return flag(:hawl_ownership) if @input["ownership_changed"] == "1"
      return flag(:asset_valuation) unless row.balance&.positive? && row.valuation_on == @date && @input["value_confirmed"] == "1"
      return flag(:exchange) unless row.rate&.positive?

      row.acquired_on = evidence_date(@input["acquired_on"]) || @recorded_acquisition
      return flag(:asset_acquisition) unless row.acquired_on && row.acquired_on <= @date

      if row.kind == "receivable"
        return flag(:asset_receivable, :religious_review) unless @input["acquisition_method"] == "trade_receivable" &&
          @input["collectible"] == "1" && @input["trade_intent"] == "1"
      else
        return flag(:asset_intent, :religious_review) unless %w[purchase exchange].include?(@input["acquisition_method"]) &&
          @input["trade_intent"] == "1"
      end
      start = capital_start
      return flag(:asset_capital) unless start && start <= row.acquired_on

      result = ZakatReview::HawlCalendar.maturity(date: @date, acquired_on: start, verified_since: start,
        calendar_confirmed: @calendar_confirmed)
      row.start_on = result[:start_on]
      row.matures_on = result[:matures_on]
      row.classification = result[:status]
      row.mature = result[:status] == :mature ? row.owned : 0
      row.pending = result[:status] == :pending ? row.owned : 0
      flag(:asset_anniversary, :unknown) if result[:status] == :unknown
    end

    def capital_start
      case @input["capital_origin"]
      when "new"
        return if row.kind == "receivable" || @input["acquisition_method"] == "exchange" || @input["funding_entry"].present?

        row.evidence = :new_capital
        row.acquired_on
      when "carried"
        if @funding_start && valid_funding? && @input["capital_confirmed"] == "1"
          row.capital_source = @funding.id
          row.evidence = :ledger_capital
          return @funding_start
        end
        source = @input["capital_evidence"].to_s.strip
        return unless @input["capital_confirmed"] == "1" && source.present? && source.length <= 200
        return unless @input["funding_entry"].blank? || valid_funding?

        row.capital_source = @funding&.id
        row.evidence = @funding ? :ledger_capital : :carried_capital
        evidence_date(@input["capital_on"])
      end
    end

    def valid_funding?
      @funding && @funding.amount.positive? && @funding.date == row.acquired_on &&
        (@funding.account_id != @account.id || @funding.trade?)
    end

    def apply_ownership(optional: false)
      raw = @input["share"].presence
      return true if optional && raw.nil?
      share = BigDecimal(raw.to_s, exception: false)
      return flag(:asset_share) unless share&.finite? && share.positive? && share <= 100
      row.share = share
      row.owned = row.balance * share / 100 if row.balance&.positive?
      true
    end

    def evidence_date(value)
      return if value.blank?
      raise ZakatReview::Report::InvalidAmount unless value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      date = Date.iso8601(value)
      raise ZakatReview::Report::InvalidAmount if date.year < 1900 || date > @date
      date
    rescue Date::Error
      raise ZakatReview::Report::InvalidAmount
    end

    def flag(issue, classification = :insufficient)
      @issue = issue
      row.classification = classification
      row.unknown = row.owned if row.owned
      false
    end
end
