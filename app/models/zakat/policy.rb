class Zakat::Policy
  RATE = BigDecimal("0.025")
  PROPOSED_SILVER_GRAMS = BigDecimal("595")
  APPROVED = [].freeze

  Pack = Data.define(:id, :version, :approval_reference, :madhhab, :monetary_group, :debt_treatment,
    :essential_needs, :nisab_basis, :weights, :calendar, :rate, :rounding, :freshness_days) do
    def supported?
      id.to_s != "" && version.to_s != "" && approval_reference.to_s != "" && madhhab == :hanafi &&
        monetary_group == :owned_cash && %i[no_debts confirmed_principal].include?(debt_treatment) &&
        essential_needs == :no_additional_deduction && required_metals && required_metals.all? { |metal| valid_weight?(metal) } &&
        calendar == :confirmed_lunar_dates && rate == Zakat::Policy::RATE &&
        %i[half_up half_even].include?(rounding) && freshness_days == 0
    end

    def required_metals
      case nisab_basis
      when :gold, :silver then [ nisab_basis ]
      when :lower_of_both then %i[gold silver]
      end
    end

    private
      def valid_weight?(metal)
        weight = Zakat::Contract.decimal(weights&.fetch(metal, nil))
        weight&.positive?
      end
  end

  def self.current
    APPROVED.first
  end

  def self.resolve(id, version)
    APPROVED.find { |pack| pack.id == id && pack.version == version && pack.supported? }
  end
end
