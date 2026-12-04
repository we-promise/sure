class Assistant::Function::CompareZakatMadhabs < Assistant::Function
  include Assistant::Function::ZakatSupport

  class << self
    def name
      "compare_zakat_madhabs"
    end

    def description
      <<~INSTRUCTIONS
        Runs the user's same records through all five profiles (Hanafi, Maliki,
        Shafi'i, Hanbali and a contemporary profile based on modern fiqh
        councils) and reports each one's status, nisab and zakat, the spread
        between them, and the contested topics with each school's rule_id. Use
        it to explain why schools reach different amounts. Read-only.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(required: [], properties: { as_of: zakat_date_param })
  end

  def call(params = {})
    lens = Zakat::Lens.new(zakat_dataset(params["as_of"]))

    {
      currency: lens.dataset.currency,
      saved_madhab: ZakatProfile.find_by(user: user)&.madhab,
      spread: lens.spread.round(2).to_f,
      columns: lens.columns.map do |column|
        result = column.result
        {
          madhab: column.madhab,
          label: column.label,
          status: result.status,
          zakatable_wealth: result.zakatable_wealth.round(2).to_f,
          nisab: result.nisab&.value&.round(2)&.to_f,
          nisab_metal: result.nisab&.metal,
          zakat: result.headline_amount.round(2).to_f,
          assessment_date: result.assessment_date
        }
      end,
      differences: lens.differences
    }
  end
end
