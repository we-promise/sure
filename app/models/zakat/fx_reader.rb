class Zakat::FxReader
  def initialize(dates:, target:)
    @target = target
    @rates = ExchangeRate.where(date: dates, to_currency: target).index_by { |rate| [ rate.from_currency, rate.date ] }
    @unavailable = {}
  end

  def call(from:, on:)
    if Zakat::Contract.currency?(from) && from == @target
      return evidence(from, on, :valid, kind: :identity, rate: Zakat::Contract::ONE, quoted_on: on, source: "same_currency")
    end
    return evidence(from, on, :invalid) unless Zakat::Contract.currency?(from) && Zakat::Contract.currency?(@target)

    row = @rates[[ from, on ]]
    return unavailable(from, on) unless row

    rate = Zakat::Contract.decimal(row.rate)
    validation = rate&.positive? ? :valid : :invalid
    evidence(from, on, validation, rate: rate, quoted_on: row.date, row_id: row.id, source: "exchange_rates:#{row.id}")
  end

  def convert(amount, fx)
    return unless amount && fx.validation == :valid

    Money.new(amount, fx.from).exchange_to(fx.to, date: fx.requested_on, custom_rate: fx.rate).amount
  end

  private
    def unavailable(from, on)
      @unavailable[[ from, on ]] ||= begin
        scope = ExchangeRate.where(from_currency: from, to_currency: @target)
        older = scope.where(date: ...on).order(date: :desc).first
        newer = scope.where("date > ?", on).order(:date).first unless older
        if older || newer
          row = older || newer
          evidence(from, on, older ? :stale : :future, quoted_on: row.date, row_id: row.id, source: "exchange_rates:#{row.id}")
        else
          evidence(from, on, :missing)
        end
      end
    end

    def evidence(from, on, validation, kind: :stored, rate: nil, quoted_on: nil, row_id: nil, source: nil)
      Zakat::Contract::FxEvidence.new(kind:, rate:, quoted_on:, requested_on: on, from:, to: @target, row_id:, source:, validation:)
    end
end
