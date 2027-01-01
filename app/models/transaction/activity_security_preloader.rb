class Transaction::ActivitySecurityPreloader
  FUND_ACCOUNT_ASSOCIATIONS = [
    { account_providers: :provider },
    { plaid_account: :plaid_item },
    :simplefin_account,
    { logo_attachment: :blob }
  ].freeze

  def initialize(records)
    @records = Array(records)
  end

  def preload
    transactions.each do |transaction|
      transaction.set_preloaded_activity_security(securities_by_id[transaction.activity_security_id.to_s])
    end
    preload_fund_accounts

    records
  end

  private
    attr_reader :records

    def entries
      @entries ||= records.filter_map do |record|
        case record
        when Entry
          record
        when Transaction
          record.entry
        end
      end
    end

    def transactions
      @transactions ||= records.filter_map do |record|
        case record
        when Transaction
          record
        when Entry
          record.entryable if record.transaction?
        end
      end
    end

    def securities_by_id
      @securities_by_id ||= begin
        security_ids = transactions.filter_map(&:activity_security_id).uniq
        return {} if security_ids.empty?

        Security.where(id: security_ids).index_by { |security| security.id.to_s }
      end
    end

    def preload_fund_accounts
      fund_entries = entries.select do |entry|
        security = entry.entryable&.activity_security if entry.transaction?
        security&.fund_scheme_identifier? &&
          (security.logo_url.blank? || security.logo_url.include?("cdn.brandfetch.io"))
      end
      account_ids = fund_entries.filter_map(&:account_id).uniq
      return if account_ids.empty?

      accounts_by_id = Account.where(id: account_ids).includes(*FUND_ACCOUNT_ASSOCIATIONS).index_by(&:id)
      preload_plaid_items(accounts_by_id.values)
      fund_entries.each do |entry|
        account = accounts_by_id[entry.account_id]
        entry.association(:account).target = account if account
      end
    end

    def preload_plaid_items(accounts)
      plaid_providers = accounts.flat_map { |account| account.account_providers.map(&:provider) }
        .select { |provider| provider.is_a?(PlaidAccount) }
        .uniq
      return if plaid_providers.empty?

      ActiveRecord::Associations::Preloader.new(records: plaid_providers, associations: :plaid_item).call
    end
end
