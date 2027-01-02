class Investment < ApplicationRecord
  include Accountable

  # Tax treatment categories:
  # - taxable: Gains taxed when realized
  # - tax_deferred: Taxes deferred until withdrawal
  # - tax_exempt: Qualified gains are tax-free
  # - tax_advantaged: Special tax benefits with conditions
  SUBTYPES = {
    # Generic like the last group, but first: the bank-sync setup screens list
    # subtypes in this order, and brokerage is the most common pick there.
    "brokerage" => { short: "Brokerage", long: "Brokerage", region: nil, tax_treatment: :taxable },

    # === United States ===
    "cash_management" => { short: "CMA", long: "Cash Management Account", region: "us", tax_treatment: :taxable },
    "401k" => { short: "401(k)", long: "401(k)", region: "us", tax_treatment: :tax_deferred },
    "roth_401k" => { short: "Roth 401(k)", long: "Roth 401(k)", region: "us", tax_treatment: :tax_exempt },
    "403b" => { short: "403(b)", long: "403(b)", region: "us", tax_treatment: :tax_deferred },
    "457b" => { short: "457(b)", long: "457(b)", region: "us", tax_treatment: :tax_deferred },
    "tsp" => { short: "TSP", long: "Thrift Savings Plan", region: "us", tax_treatment: :tax_deferred },
    "ira" => { short: "IRA", long: "Traditional IRA", region: "us", tax_treatment: :tax_deferred },
    "roth_ira" => { short: "Roth IRA", long: "Roth IRA", region: "us", tax_treatment: :tax_exempt },
    "sep_ira" => { short: "SEP IRA", long: "SEP IRA", region: "us", tax_treatment: :tax_deferred },
    "simple_ira" => { short: "SIMPLE IRA", long: "SIMPLE IRA", region: "us", tax_treatment: :tax_deferred },
    "529_plan" => { short: "529 Plan", long: "529 Education Savings Plan", region: "us", tax_treatment: :tax_advantaged },
    "hsa" => { short: "HSA", long: "Health Savings Account", region: "us", tax_treatment: :tax_advantaged },
    "ugma" => { short: "UGMA", long: "UGMA Custodial Account", region: "us", tax_treatment: :taxable },
    "utma" => { short: "UTMA", long: "UTMA Custodial Account", region: "us", tax_treatment: :taxable },
    "stock_plan" => { short: "Stock plan", long: "Employer stock plan (RSUs, options)", region: "us", tax_treatment: :taxable },

    # === United Kingdom ===
    "isa" => { short: "ISA", long: "Individual Savings Account", region: "uk", tax_treatment: :tax_exempt },
    "lisa" => { short: "LISA", long: "Lifetime ISA", region: "uk", tax_treatment: :tax_exempt },
    "sipp" => { short: "SIPP", long: "Self-Invested Personal Pension", region: "uk", tax_treatment: :tax_deferred },
    "workplace_pension_uk" => { short: "Pension", long: "Workplace Pension", region: "uk", tax_treatment: :tax_deferred },

    # === Canada ===
    "tfsa" => { short: "TFSA", long: "Tax-Free Savings Account", region: "ca", tax_treatment: :tax_exempt },
    "rrsp" => { short: "RRSP", long: "Registered Retirement Savings Plan", region: "ca", tax_treatment: :tax_deferred },
    "non-registered" => { short: "Non-Registered", long: "Non-Registered Investment Account", region: "ca", tax_treatment: :taxable },
    "fhsa" => { short: "FHSA", long: "First Home Savings Account", region: "ca", tax_treatment: :tax_exempt },
    "rdsp" => { short: "RDSP", long: "Registered Disability Savings Plan", region: "ca", tax_treatment: :tax_advantaged },
    "resp" => { short: "RESP", long: "Registered Education Savings Plan", region: "ca", tax_treatment: :tax_advantaged },
    "dpsp" => { short: "DPSP", long: "Deferred Profit Sharing Plan", region: "ca", tax_treatment: :tax_deferred },
    "prpp" => { short: "PRPP", long: "Pooled Registered Pension Plan", region: "ca", tax_treatment: :tax_deferred },
    "lira" => { short: "LIRA", long: "Locked-In Retirement Account", region: "ca", tax_treatment: :tax_deferred },
    "rrif" => { short: "RRIF", long: "Registered Retirement Income Fund", region: "ca", tax_treatment: :tax_deferred },
    "lif" => { short: "LIF", long: "Life Income Fund", region: "ca", tax_treatment: :tax_deferred },
    "lrif" => { short: "LRIF", long: "Locked-In Retirement Income Fund", region: "ca", tax_treatment: :tax_deferred },
    "prif" => { short: "PRIF", long: "Prescribed Registered Retirement Income Fund", region: "ca", tax_treatment: :tax_deferred },
    "rlif" => { short: "RLIF", long: "Restricted Life Income Fund", region: "ca", tax_treatment: :tax_deferred },

    # === Australia ===
    "super" => { short: "Super", long: "Superannuation", region: "au", tax_treatment: :tax_deferred },
    "smsf" => { short: "SMSF", long: "Self-Managed Super Fund", region: "au", tax_treatment: :tax_deferred },

    # === France ===
    "assurance_vie" => { short: "AV", long: "Assurance Vie", region: "fr", tax_treatment: :tax_advantaged },
    "pea" => { short: "PEA", long: "Plan d'Épargne en Actions", region: "fr", tax_treatment: :tax_advantaged },

    # === Germany ===
    "riester" => { short: "Riester", long: "Riester-Rente", region: "de", tax_treatment: :tax_deferred },

    # === Switzerland ===
    "pillar_3a" => { short: "Pillar 3a", long: "Private Pension (Pillar 3a)", region: "ch", tax_treatment: :tax_deferred },

    # === Sweden ===
    # ISK and KF replace capital gains tax with a yearly flat-rate tax on the account value.
    "isk" => { short: "ISK", long: "Investeringssparkonto", region: "se", tax_treatment: :tax_advantaged },
    "kapitalforsakring" => { short: "KF", long: "Kapitalförsäkring", region: "se", tax_treatment: :tax_advantaged },
    "aktie_och_fondkonto" => { short: "AF-konto", long: "Aktie- och fondkonto", region: "se", tax_treatment: :taxable },
    "tjanstepension" => { short: "Tjänstepension", long: "Tjänstepension", region: "se", tax_treatment: :tax_deferred },
    "premiepension" => { short: "PPM", long: "Premiepension", region: "se", tax_treatment: :tax_deferred },
    "ips" => { short: "IPS", long: "Individuellt pensionssparande", region: "se", tax_treatment: :tax_deferred },
    "pensionsforsakring" => { short: "Pensionsförsäkring", long: "Pensionsförsäkring", region: "se", tax_treatment: :tax_deferred },

    # === Poland ===
    "ike" => { short: "IKE", long: "Individual Retirement Account (IKE)", region: "pl", tax_treatment: :tax_exempt },
    "ikze" => { short: "IKZE", long: "Individual Retirement Security Account (IKZE)", region: "pl", tax_treatment: :tax_deferred },

    # === India ===
    # Pensions & insurance
    "nps" => { short: "NPS", long: "National Pension System", region: "in", tax_treatment: :tax_advantaged },
    "apy" => { short: "APY", long: "Atal Pension Yojana", region: "in", tax_treatment: :tax_advantaged },
    "life_insurance" => { short: "Life Insurance", long: "Life Insurance", region: "in", tax_treatment: :tax_advantaged },
    # Equity / market-linked
    "indian_stocks" => { short: "Indian Stocks", long: "Indian Stocks (Demat)", region: "in", tax_treatment: :taxable },
    "indian_equity" => { short: "Indian Equity", long: "Indian Equity", region: "in", tax_treatment: :taxable },
    "indian_etf" => { short: "Indian ETF", long: "Indian ETF", region: "in", tax_treatment: :taxable },
    # Fixed-income / small-savings
    "epf" => { short: "EPF", long: "Employees' Provident Fund", region: "in", tax_treatment: :tax_advantaged },
    "ppf" => { short: "PPF", long: "Public Provident Fund", region: "in", tax_treatment: :tax_exempt },
    "ssy" => { short: "SSY", long: "Sukanya Samriddhi Yojana", region: "in", tax_treatment: :tax_exempt },
    "nsc" => { short: "NSC", long: "National Savings Certificate", region: "in", tax_treatment: :tax_advantaged },
    "scss" => { short: "SCSS", long: "Senior Citizens' Savings Scheme", region: "in", tax_treatment: :taxable },
    "fd" => { short: "FD", long: "Fixed Deposit", region: "in", tax_treatment: :taxable },
    "rd" => { short: "RD", long: "Recurring Deposit", region: "in", tax_treatment: :taxable },
    "pomis" => { short: "POMIS", long: "Post Office Monthly Income Scheme", region: "in", tax_treatment: :taxable },
    "kvp" => { short: "KVP", long: "Kisan Vikas Patra", region: "in", tax_treatment: :taxable },
    # Bonds
    "g_sec" => { short: "G-Sec", long: "Government Securities (G-Secs)", region: "in", tax_treatment: :taxable },
    "sdl" => { short: "SDL", long: "State Development Loans (SDLs)", region: "in", tax_treatment: :taxable },
    "corporate_bond" => { short: "Corporate Bond", long: "Corporate Bond", region: "in", tax_treatment: :taxable },
    "infrastructure_bond" => { short: "Infra Bond", long: "Infrastructure Bond", region: "in", tax_treatment: :tax_advantaged },
    "tax_free_bond" => { short: "Tax-Free Bond", long: "Tax-Free Bond", region: "in", tax_treatment: :tax_exempt },
    # India-specific gold instruments
    "gold_etf" => { short: "Gold ETF", long: "Gold ETF", region: "in", tax_treatment: :taxable },
    "gold_mf" => { short: "Gold MF", long: "Gold Mutual Fund", region: "in", tax_treatment: :taxable },
    "sgb" => { short: "SGB", long: "Sovereign Gold Bond", region: "in", tax_treatment: :tax_advantaged },

    # === Generic (available everywhere) ===
    "pension" => { short: "Pension", long: "Pension", region: nil, tax_treatment: :tax_deferred },
    "retirement" => { short: "Retirement", long: "Retirement Account", region: nil, tax_treatment: :tax_deferred },
    "mutual_fund" => { short: "Mutual Fund", long: "Mutual Fund", region: nil, tax_treatment: :taxable },
    "gold" => { short: "Gold", long: "Gold (physical or digital)", region: nil, tax_treatment: :taxable },
    "angel" => { short: "Angel", long: "Angel Investment", region: nil, tax_treatment: :taxable },
    "trust" => { short: "Trust", long: "Trust", region: nil, tax_treatment: :taxable },
    "other" => { short: "Other", long: "Other Investment", region: nil, tax_treatment: :taxable }
  }.freeze

  REGIONS = %w[us uk ca au fr de ch se pl in].freeze

  # The regions that use each currency.
  CURRENCY_REGIONS = {
    "USD" => %w[us], "GBP" => %w[uk], "CAD" => %w[ca], "AUD" => %w[au], "EUR" => %w[fr de],
    "CHF" => %w[ch], "SEK" => %w[se], "PLN" => %w[pl], "INR" => %w[in]
  }.freeze

  def tax_treatment
    SUBTYPES.dig(subtype, :tax_treatment) || :taxable
  end

  # An employer stock plan, where grants and their vesting schedules live.
  def stock_plan?
    subtype == "stock_plan"
  end

  class << self
    def color
      "#1570EF"
    end

    def classification
      "asset"
    end

    def icon
      "chart-line"
    end

    def region_label_for(region)
      I18n.t("accounts.subtype_regions.#{region || 'generic'}")
    end

    # Returns subtypes grouped by region for grouped_options_for_select: the
    # family's home region first, then General, then the remaining regions.
    # `regions` limits which country groups appear (General always does), and
    # `selected`, one subtype or several, keeps an existing account's group
    # visible when filtered out.
    def subtypes_grouped_for_select(country: nil, regions: REGIONS, selected: nil)
      visible = Array(regions) | Array(selected).filter_map { |subtype| SUBTYPES.dig(subtype, :region) }
      grouped = SUBTYPES.group_by { |_, v| v[:region] }

      [ region_for_country(country), nil, *REGIONS ].uniq.filter_map do |region|
        next unless grouped[region]
        next unless region.nil? || visible.include?(region)

        [ region_label_for(region), grouped[region].map { |k, _v| [ long_subtype_label_for(k), k ] } ]
      end
    end

    # Regions are lowercase ISO 3166 alpha-2 codes (families.country values),
    # except the United Kingdom, which keeps its historical "uk" key.
    def region_for_country(country)
      code = country.to_s.downcase
      code = "uk" if code == "gb"
      code if REGIONS.include?(code)
    end

    # Regions shown when a family has not picked its own: its home region, or
    # every region when its country or currency has no dedicated account types. A currency
    # from elsewhere adds its regions, since the country defaults to US and may
    # never have been set. One the home region uses adds nothing, so a French
    # family is not offered Germany's types for sharing the euro.
    def default_regions_for(country:, currency:)
      region = region_for_country(country)
      currency_regions = CURRENCY_REGIONS[currency]
      return REGIONS unless region && currency_regions

      currency_regions.include?(region) ? [ region ] : [ region, *currency_regions ]
    end
  end
end
