module Zakat
  module Madhhab
    class Hanafi
      # Which part of an account counts toward zakat under the Hanafi school.
      # RULES are matched top to bottom; the first match wins. Each rule lists
      # the lines it produces. Evidence points at zakat-rulings.md sections.
      class AccountRules
        RULES = [
          {
            account_type: "Depository", subtypes: %w[cash checking],
            lines: [ { treatment: :zakatable, amount: :balance } ],
            evidence: "Account types: Depository cash/checking"
          },
          {
            account_type: "Depository",
            lines: [ { treatment: :needs_answer, question_key: :islamic_or_conventional } ],
            evidence: "Account types: Depository savings/cd/money_market"
          },
          {
            account_type: "Investment", subtypes: %w[gold],
            lines: [ { treatment: :zakatable, amount: :balance } ],
            evidence: "Account types: Investment gold"
          },
          {
            account_type: "Investment",
            lines: [
              { treatment: :zakatable, amount: :cash_balance, part: :cash },
              { treatment: :zakatable, amount: :precious_metal_holdings, part: :precious_metal_holdings },
              { treatment: :needs_answer, amount: :remaining_holdings, part: :remaining_holdings, question_key: :holding_intent }
            ],
            evidence: "Securities: cash, precious_metal"
          },
          {
            account_type: "Crypto",
            lines: [
              { treatment: :zakatable, amount: :cash_balance, part: :cash },
              { treatment: :needs_answer, amount: :remaining_holdings, part: :remaining_holdings, question_key: :crypto_ruling }
            ],
            evidence: "Account types: Crypto (DISPUTED)"
          },
          {
            account_type: "OtherAsset", metal_marked: true,
            lines: [ { treatment: :zakatable, amount: :balance } ],
            evidence: "Madhhab-dependent rules: jewellery (Hanafi: all gold/silver, worn or not)"
          },
          {
            account_type: "OtherAsset",
            lines: [ { treatment: :needs_answer, question_key: :other_asset_kind } ],
            evidence: "Account types: OtherAsset"
          },
          {
            account_type: "Property",
            lines: [ { treatment: :exempt, reason: :personal_use_assumed } ],
            evidence: "Bukhari 1464"
          },
          {
            account_type: "Vehicle",
            lines: [ { treatment: :exempt, reason: :personal_use_assumed } ],
            evidence: "Bukhari 1464"
          },
          {
            account_type: "CreditCard",
            lines: [ { treatment: :deductible, amount: :balance } ],
            evidence: "Madhhab-dependent rules: debts (Hanafi deducts)"
          },
          {
            account_type: "OtherLiability",
            lines: [ { treatment: :deductible, amount: :balance } ],
            evidence: "Madhhab-dependent rules: debts (Hanafi deducts)"
          },
          {
            account_type: "Loan",
            lines: [ { treatment: :needs_answer, question_key: :loan_deduction } ],
            evidence: "IDK: long-term loan deduction unknown"
          },
          {
            lines: [ { treatment: :needs_answer, question_key: :unknown_account_type } ],
            evidence: "Hard rule 9: no matching rule means needs_answer"
          }
        ].freeze

        PRECIOUS_METAL = "precious_metal".freeze

        attr_reader :settings

        def initialize(settings)
          @settings = settings
        end

        def classify(account)
          rule = RULES.find { |candidate| matches?(candidate, account) }

          lines = rule[:lines].flat_map { |spec| build_lines(account, spec, rule[:evidence]) }
          return lines unless account.exclude_from_reports?

          lines.map { |line| line.reason ? line : line.with(reason: :excluded_from_reports) }
        end

        private
          def matches?(rule, account)
            return false if rule[:account_type] && rule[:account_type] != account.accountable_type
            return false if rule[:subtypes] && !rule[:subtypes].include?(account.subtype.to_s)
            return false if rule.key?(:metal_marked) && rule[:metal_marked] != settings.metal_for(account).present?

            true
          end

          # Returns the line for this spec, plus a needs_answer line for each
          # holding that has no exchange rate into the account currency.
          # A line whose amount comes out as zero is left out.
          def build_lines(account, spec, evidence)
            amount, unconvertible = spec[:amount] ? amount_for(account, spec[:amount]) : [ nil, [] ]

            lines = []
            unless amount&.zero?
              lines << Zakat::Line.new(
                account: account,
                label: label_for(account, spec[:part]),
                treatment: spec[:treatment],
                amount: amount,
                reason: spec[:reason],
                question_key: spec[:question_key],
                evidence: evidence
              )
            end

            lines + unconvertible.map { |holding| missing_rate_line(account, holding, evidence) }
          end

          def amount_for(account, strategy)
            case strategy
            when :balance then [ Money.new(account.balance, account.currency), [] ]
            when :cash_balance then [ Money.new(account.cash_balance || 0, account.currency), [] ]
            when :precious_metal_holdings then holdings_sum(account, precious_metal_holdings(account))
            when :remaining_holdings then remaining_holdings(account)
            end
          end

          # An account with no holdings records (e.g. a manually valued crypto
          # wallet) keeps its non-cash value in balance - cash_balance.
          def remaining_holdings(account)
            holdings = current_holdings(account)
            if holdings.empty?
              non_cash = account.balance - (account.cash_balance || 0)
              return [ Money.new(non_cash, account.currency), [] ]
            end

            holdings_sum(account, holdings - precious_metal_holdings(account))
          end

          def holdings_sum(account, holdings)
            total = Money.new(0, account.currency)
            unconvertible = []

            holdings.each do |holding|
              total += Money.new(holding.amount, holding.currency).exchange_to(account.currency, date: holding.date)
            rescue Money::ConversionError
              unconvertible << holding
            end

            [ total, unconvertible ]
          end

          def precious_metal_holdings(account)
            current_holdings(account).select { |holding| holding.security&.asset_sub_class == PRECIOUS_METAL }
          end

          def current_holdings(account)
            @current_holdings ||= {}
            @current_holdings[account.id] ||= account.current_holdings.includes(:security).to_a
          end

          # Amount stays in the holding's own currency: there is no rate to
          # convert it, and this line is not counted.
          def missing_rate_line(account, holding, evidence)
            Zakat::Line.new(
              account: account,
              label: holding.security&.name.presence || holding.security&.ticker || account.name,
              treatment: :needs_answer,
              amount: Money.new(holding.amount, holding.currency),
              reason: :missing_exchange_rate,
              question_key: :missing_exchange_rate,
              evidence: evidence
            )
          end

          def label_for(account, part)
            return account.name unless part

            I18n.t("zakat.line_parts.#{part}", name: account.name, default: "%{name} (#{part.to_s.humanize(capitalize: false)})")
          end
      end
    end
  end
end
