class ZakatReview::MetalLots
  class Invalid < ArgumentError; end

  METALS = %w[gold silver].freeze
  UNITS = { "g" => 1, "kg" => 1000, "ozt" => BigDecimal("31.1034768") }.freeze
  PURPOSES = %w[savings jewelry trade review].freeze
  METHODS = %w[purchase gift inheritance exchange].freeze
  FIELDS = %i[metal label account_id weight unit purity purity_unit acquired_on acquisition_method share purpose disposals].freeze
  MAX_LOTS = 100

  Lot = Struct.new(:metal, :label, :account_id, :date, :fine_weight, :changes, :purpose, :method, :share, keyword_init: true) do
    def weight_on(day)
      return 0 if date > day

      fine_weight - changes.sum { |sold_on, weight| sold_on <= day ? weight : 0 }
    end
  end

  attr_reader :lots, :issues, :rows

  def initialize(inputs:, date:, accounts:, opening_dates:)
    @date, @accounts, @opening_dates = date, accounts.index_by(&:id), opening_dates
    @issues, @rows = [], []
    raise Invalid if inputs.size > MAX_LOTS

    candidates = inputs.reject { |input| input.values_at("metal", "weight", "label", "account_id").all?(&:blank?) }
    @lots = candidates.filter_map { |input| read(input) }
    raise Invalid unless candidates.uniq.size == candidates.size
  end

  def first_gold_date
    savings("gold").map(&:date).min
  end

  def gold_on(day)
    savings("gold").sum { |lot| lot.weight_on(day) }
  end

  def needs_silver_price?
    lots.any? { |lot| lot.metal == "silver" && lot.purpose == "savings" && lot.weight_on(@date).positive? }
  end

  def assess(hawl:, prices:, calendar_confirmed:)
    silver_since, silver_below = silver_nisab_history
    lots.each do |lot|
      weight = lot.weight_on(@date)
      next if weight.zero?

      result = case lot.purpose
      when "jewelry"
        { status: :exempt }
      when "savings"
        if lot.metal == "gold"
          hawl.acquisition_maturity(lot.date)
        else
          ZakatReview::HawlCalendar.maturity(date: @date, acquired_on: lot.date, verified_since: silver_since,
            last_below: silver_below, calendar_confirmed: calendar_confirmed)
        end
      else
        @issues << :metal_ruling
        { status: :religious_review }
      end
      if result[:status] == :unknown && (lot.metal == "gold" ? hawl.nisab_status != :below : silver_since.present?)
        @issues << :metal_hawl
      end
      price = prices.fetch(lot.metal)
      @rows << result.merge(metal: lot.metal, label: lot.label, acquired_on: lot.date, share: lot.share,
        weight: weight, price: price, value: price && weight * price)
    end
    @issues.uniq!
  end

  def values(metal)
    savings_rows = rows.select { |row| row[:metal] == metal && %i[mature pending unknown].include?(row[:status]) }
    [ savings_rows.sum { |row| row[:value] || 0 }, savings_rows.sum { |row| row[:status] == :mature ? row[:value] || 0 : 0 } ]
  end

  def weight(metal)
    savings(metal).sum { |lot| lot.weight_on(@date) }
  end

  private
    def savings(metal)
      lots.select { |lot| lot.metal == metal && lot.purpose == "savings" }
    end

    def read(input)
      metal, label, account_id, unit, unit_of_purity, purpose, method =
        input.values_at("metal", "label", "account_id", "unit", "purity_unit", "purpose", "acquisition_method")
      raise Invalid unless METALS.include?(metal) && UNITS.key?(unit) && PURPOSES.include?(purpose) && label.to_s.length <= 120
      if account_id.present?
        account = @accounts[account_id]
        raise Invalid unless account && (account.investment? || account.accountable_type == "OtherAsset")
      end
      purity = number(input["purity"])
      maximum = case unit_of_purity
      when "karat" then 24 if metal == "gold"
      when "percent" then 100
      when "fineness" then 1000
      end
      raise Invalid unless maximum && purity <= maximum
      share = number(input["share"].presence || (100 if account_id.blank?))
      raise Invalid if share > 100
      gross = number(input["weight"])
      factor = UNITS.fetch(unit) * purity / maximum * share / 100
      acquired_on = input["acquired_on"].present? ? date(input["acquired_on"]) : @opening_dates[account_id]
      unless (purpose == "jewelry" && acquired_on.nil?) || (acquired_on && METHODS.include?(method))
        @issues << :metal_acquisition
        @rows << { metal: metal, label: label, weight: gross * factor, share: share, status: :insufficient }
        return
      end
      raise Invalid if input["disposals"].to_s.bytesize > 12_000

      changes = input["disposals"].to_s.lines.filter_map do |line|
        next if line.blank?
        day, quantity, extra = line.strip.split(",", -1).map(&:strip)
        sold_on = date(day)
        raise Invalid if extra || (acquired_on && sold_on < acquired_on)

        [ sold_on, number(quantity) ]
      end
      raise Invalid if changes.sum(&:last) > gross

      Lot.new(metal: metal, label: label, account_id: account_id.presence, date: acquired_on || changes.map(&:first).min || @date, fine_weight: gross * factor,
        changes: changes.map { |day, weight| [ day, weight * factor ] }, purpose: purpose, method: method, share: share)
    end

    def silver_nisab_history
      deltas = Hash.new(0)
      savings("silver").each do |lot|
        deltas[lot.date] += lot.fine_weight
        lot.changes.each { |day, weight| deltas[day] -= weight }
      end
      since = below = nil
      balance = 0
      deltas.sort.each do |day, change|
        balance += change
        if balance >= ZakatReview::Calculation::SILVER_NISAB
          since ||= day
        else
          since = nil
          below = day
        end
      end
      [ since, below ]
    end

    def number(raw)
      raise Invalid unless raw.to_s.match?(/\A\d{1,16}(?:\.\d{1,8})?\z/)
      amount = BigDecimal(raw.to_s)
      raise Invalid unless amount.positive?

      amount
    end

    def date(raw)
      raise Invalid unless raw.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      day = Date.iso8601(raw)
      raise Invalid if day.year < 1900 || day.future?

      day
    rescue Date::Error
      raise Invalid
    end
end
