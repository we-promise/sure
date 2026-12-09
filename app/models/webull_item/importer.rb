# frozen_string_literal: true

class WebullItem::Importer
  include WebullAccount::DataHelpers

  INITIAL_HISTORY = 5.years
  INCREMENTAL_OVERLAP = 30.days

  attr_reader :webull_item, :webull_provider

  def initialize(webull_item, webull_provider:)
    @webull_item = webull_item
    @webull_provider = webull_provider
  end

  def import
    upstream_ids = import_accounts

    webull_item.linked_webull_accounts.each do |webull_account|
      import_holdings(webull_account)
      import_activities(webull_account)
    end

    prune_unlinked_accounts(upstream_ids)
    webull_item.upsert_webull_snapshot!(stats)

    accounts_failed = stats.fetch("accounts_skipped", 0)
    transactions_failed = stats.fetch("transactions_failed", 0)
    { success: accounts_failed.zero? && transactions_failed.zero?, accounts_failed: accounts_failed, transactions_failed: transactions_failed }
  rescue Provider::Webull::AuthenticationError => e
    webull_item.forget_access_token if e.error_type == :unauthorized
    webull_item.update!(status: :requires_update)
    raise
  end

  private

    def stats
      @stats ||= {}
    end

    def count(key, by = 1)
      stats[key] = stats.fetch(key, 0) + by
    end

    def import_accounts
      accounts = webull_provider.list_accounts.map { |account| WebullAccount.normalize_payload(account) }
      stats["total_accounts"] = accounts.size

      accounts.filter_map do |data|
        account_id = data[:account_id].to_s
        next if account_id.blank?

        guarded("account", failure_stat: "accounts_skipped") do
          webull_account = webull_item.webull_accounts.find_or_initialize_by(account_id: account_id)
          webull_account.upsert_from_webull!(data, balance: webull_provider.get_balance(account_id: account_id))
          count("accounts_imported")
        end
        account_id
      end
    end

    def import_holdings(webull_account)
      positions = guarded("holdings", account_id: webull_account.id) { webull_provider.get_positions(account_id: webull_account.account_id) }
      return if positions.nil?

      webull_account.upsert_holdings_snapshot!(positions.map { |position| WebullAccount.normalize_payload(position) })
      count("holdings_found", positions.size)
    end

    def import_activities(webull_account)
      start_date = history_start_date(webull_account)
      orders = guarded("orders", account_id: webull_account.id) { webull_provider.get_orders(account_id: webull_account.account_id, start_date: start_date) }
      cash = guarded("cash_activities", account_id: webull_account.id) { webull_provider.get_cash_activities(account_id: webull_account.account_id, start_date: start_date) }
      return if orders.nil? && cash.nil?

      records = filled_orders(orders.to_a).map { |order| activity_record("order", order) } +
                cash.to_a.map { |activity| activity_record("cash", activity) }
      records.compact!

      merged = (Array(webull_account.raw_activities_payload) + records).index_by { |record| record["external_id"] }.values
      # History counts as fetched only when both requests succeeded, so a failed one is retried from the same start.
      webull_account.update!(
        raw_activities_payload: merged,
        last_activities_sync: orders && cash ? Time.current : webull_account.last_activities_sync
      )
      count("activities_found", records.size)
    end

    # nil when the request failed, so a failure is never mistaken for an empty result.
    def guarded(context, failure_stat: "transactions_failed", account_id: nil)
      yield
    rescue Provider::Webull::AuthenticationError
      raise
    rescue => e
      Rails.logger.warn "WebullItem::Importer - Failed to import #{context}: #{e.class} - #{e.message}"
      register_error(e, context: context, account_id: account_id)
      count(failure_stat)
      nil
    end

    def history_start_date(webull_account)
      explicit = webull_account.sync_start_date || webull_item.sync_start_date&.to_date
      return explicit if explicit.present?

      if webull_account.last_activities_sync.present?
        (webull_account.last_activities_sync - INCREMENTAL_OVERLAP).to_date
      else
        INITIAL_HISTORY.ago.to_date
      end
    end

    # Historical orders arrive grouped (a combo and its legs); only fills move money.
    def filled_orders(groups)
      groups.flat_map do |group|
        data = WebullAccount.normalize_payload(group)
        data[:orders].is_a?(Array) ? data[:orders] : [ data ]
      end.select { |order| parse_decimal(order[:filled_quantity]).to_d.positive? }
    end

    def activity_record(kind, payload)
      data = WebullAccount.normalize_payload(payload)
      id = kind == "order" ? (data[:order_id].presence || data[:client_order_id].presence) : data[:id].presence
      return nil if id.blank?

      data.to_h.merge("kind" => kind, "external_id" => "webull_#{kind}_#{id}")
    end

    def prune_unlinked_accounts(upstream_ids)
      return if upstream_ids.empty?

      webull_item.unlinked_webull_accounts.where.not(account_id: upstream_ids).destroy_all
    end

    def register_error(error, **context)
      stats["errors"] ||= []
      stats["errors"] << { message: error.message, context: context.compact.to_s, timestamp: Time.current.iso8601 }
    end
end
