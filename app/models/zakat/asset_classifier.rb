require "bigdecimal"

module Zakat
  class AssetClassifier
    MADHHABS = %w[hanafi shafii maliki hanbali].freeze

    # The backend supplies an authorized, dated snapshot and confirms ownership.
    def initialize(assets:, currency:, madhhab: nil)
      @assets = assets
      @currency = currency
      @madhhab = madhhab.to_s
    end

    def call
      result = { included: [], excluded: [], unresolved: [], missing_data: [] }

      @assets.each do |asset|
        id = asset.fetch(:id)
        group, amount, reason, missing_data = classify(asset)
        result[group] << { id: id, amount: amount, reason: reason }
        result[:missing_data] << "#{missing_data} for asset #{id}" if missing_data
      end

      result
    end

    private
      def classify(asset)
        unless MADHHABS.include?(@madhhab)
          return [ :unresolved, nil, "Assessment school is unsupported or unknown", "Provide a supported madhhab" ]
        end

        kind = asset[:kind].to_s.downcase
        case kind
        when "cash"
          classify_cash(asset)
        when "depository"
          unless asset[:subtype].to_s == "checking"
            return [ :unresolved, nil, "Current-account terms are unconfirmed or unsupported", "Confirm the bank product" ]
          end

          classify_cash(asset)
        when "property", "vehicle"
          if [ "", "unknown" ].include?(asset[:purpose].to_s)
            return [ :unresolved, nil, "Acquisition purpose is unconfirmed", "Confirm acquisition purpose" ]
          end

          [ :unresolved, nil, "No approved rule for this asset in the current scope" ]
        when ""
          [ :unresolved, nil, "Asset kind is unknown", "Confirm asset kind" ]
        else
          [ :unresolved, nil, "No approved rule for this asset in the current scope" ]
        end
      end

      def classify_cash(asset)
        if @currency.to_s.strip.empty?
          return [ :unresolved, nil, "Assessment currency is unknown", "Provide an assessment currency" ]
        end

        if !asset[:attributed_balance].nil?
          amount = decimal(asset[:attributed_balance])
        else
          share = decimal(asset[:ownership_fraction])
          unless share && share <= 1
            return [ :unresolved, nil, "Financial ownership share is unconfirmed", "Provide an ownership fraction or attributed balance" ]
          end

          if (asset[:currency] || @currency) == @currency
            balance = decimal(asset[:balance])
          else
            balance = decimal(asset[:converted_balance])
            unless balance
              return [ :unresolved, nil, "Converted cash balance is unavailable or invalid", "Provide a converted balance" ]
            end
          end

          amount = balance * share if balance
        end

        unless amount
          return [ :unresolved, nil, "An eligible owned cash balance could not be established", "Review the dated cash balance" ]
        end

        [ :included, amount, "Confirmed owned monetary balance" ]
      end

      def decimal(value)
        amount = BigDecimal(value.to_s, exception: false)
        amount if amount&.finite? && amount >= 0
      end
  end
end
