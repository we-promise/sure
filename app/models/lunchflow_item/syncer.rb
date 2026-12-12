class LunchflowItem::Syncer < ProviderItem::Syncer
  private

    def credentials_error?(error)
      error.is_a?(Provider::Lunchflow::LunchflowError) && error.error_type.in?([ :unauthorized, :access_forbidden ])
    end

    # Collects a data quality warning if any linked accounts are investment or crypto accounts.
    # Lunchflow cannot provide activity labels (Buy, Sell, Dividend, etc.) for investment transactions,
    # which may affect budget accuracy.
    def collect_processing_warnings(sync, linked_lunchflow_accounts, import_result)
      chosen_start = provider_item.sync_start_date
      configured_start_date = provider_item.family.local_date(chosen_start) if chosen_start
      # A failed fetch leaves the old payload in place. Only successful
      # transaction fetches can establish a current observation.
      fetched_ids = import_result[:transaction_fetch_account_ids] if import_result.is_a?(Hash)
      fetched_accounts = linked_lunchflow_accounts.where(id: fetched_ids.is_a?(Array) ? fetched_ids : [])
      collect_posted_activity(sync, provider_accounts: fetched_accounts, source: "lunchflow", family: provider_item.family,
        start_date: sync.window_start_date || configured_start_date, configured_start_date: configured_start_date)

      investment_accounts = linked_lunchflow_accounts.select do |la|
        account = la.current_account
        account&.accountable_type.in?(%w[Investment Crypto])
      end

      return if investment_accounts.empty?

      collect_data_quality_stats(sync,
        warnings: investment_accounts.size,
        details: [ {
          message: I18n.t("provider_warnings.limited_investment_data"),
          severity: "warning"
        } ]
      )
    end
end
