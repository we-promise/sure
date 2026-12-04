module Zakat
  # A user's zakat settings, stored under users.preferences["zakat"].
  # Zakat is off until the user turns it on; nothing is written until #update!.
  # #update! raises ArgumentError for an invalid value and writes nothing.
  class Settings
    NISAB_BASES = %w[gold_85g silver_595g lower_of_two].freeze
    METALS = %w[gold silver].freeze
    KEY = "zakat".freeze

    attr_reader :user

    def initialize(user)
      @user = user
    end

    def enabled? = stored["enabled"] == true
    def madhhab = stored["madhhab"].presence || Zakat::Madhhab.available.first
    def nisab_basis = stored["nisab_basis"].presence
    def version = stored["version"] || Zakat::Config.settings_version

    def zakat_date
      value = stored["zakat_date"]
      Date.iso8601(value) if value.present?
    rescue Date::Error
      nil
    end

    # Only an account the user owns can be marked as gold or silver.
    def metal_for(account)
      return nil unless account.owner_id == user.id

      stored.dig("accounts", account.id.to_s, "metal").presence
    end

    # attrs: any of :enabled, :madhhab, :nisab_basis, :zakat_date and
    # :accounts ({ account_id => { metal: "gold" | "silver" | nil } }).
    # A blank metal unmarks that account; ids the user doesn't own are ignored.
    def update!(attrs)
      changes = normalize(attrs.to_h.stringify_keys)

      user.with_locked_preferences do |prefs|
        current = prefs[KEY].is_a?(Hash) ? prefs[KEY] : {}
        accounts = merge_accounts(current["accounts"], changes.delete("accounts"))
        prefs[KEY] = current.merge(changes).merge("accounts" => accounts, "version" => Zakat::Config.settings_version)
      end

      @stored = nil
      self
    end

    private
      def stored
        @stored ||= begin
          value = user.preferences&.dig(KEY)
          value.is_a?(Hash) ? value : {}
        end
      end

      def normalize(attrs)
        unknown = attrs.keys - %w[enabled madhhab nisab_basis zakat_date accounts]
        raise ArgumentError, "Unknown zakat settings: #{unknown.join(', ')}" if unknown.any?

        attrs.each_with_object({}) do |(key, value), result|
          result[key] =
            case key
            when "enabled" then ActiveModel::Type::Boolean.new.cast(value) == true
            when "madhhab" then validate_inclusion(key, value, Zakat::Madhhab.available)
            when "nisab_basis" then value.blank? ? nil : validate_inclusion(key, value, NISAB_BASES)
            when "zakat_date" then normalize_date(value)
            when "accounts" then normalize_accounts(value)
            end
        end
      end

      def validate_inclusion(key, value, allowed)
        value = value.to_s
        raise ArgumentError, "Invalid zakat #{key}: #{value.inspect}" unless allowed.include?(value)

        value
      end

      def normalize_date(value)
        return nil if value.blank?
        return value.iso8601 if value.is_a?(Date)

        Date.iso8601(value.to_s).iso8601
      rescue Date::Error
        raise ArgumentError, "Invalid zakat zakat_date: #{value.inspect}"
      end

      def normalize_accounts(value)
        raise ArgumentError, "Invalid zakat accounts: #{value.inspect}" unless value.respond_to?(:to_h)

        owned_ids = user.family.accounts.where(owner_id: user.id).pluck(:id).map(&:to_s)

        value.to_h.each_with_object({}) do |(account_id, options), result|
          next unless owned_ids.include?(account_id.to_s)

          metal = options.to_h.stringify_keys["metal"]
          result[account_id.to_s] = metal.blank? ? nil : validate_inclusion("metal", metal, METALS)
        end
      end

      def merge_accounts(existing, changes)
        accounts = existing.is_a?(Hash) ? existing.deep_dup : {}

        (changes || {}).each do |account_id, metal|
          metal ? accounts[account_id] = { "metal" => metal } : accounts.delete(account_id)
        end

        accounts
      end
  end
end
