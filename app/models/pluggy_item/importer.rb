# frozen_string_literal: true

class PluggyItem::Importer
  # How far before an account's last complete import its transactions are
  # read again. Card purchases stay pending, and can change, until their bill closes.
  TRANSACTIONS_LOOKBACK = 60.days

  # Imports the connection's accounts, transactions and investments into
  # PluggyAccount snapshots. Linked accounts are processed afterwards by the
  # syncer, once per sync.
  def initialize(pluggy_item, pluggy_provider:, sync_start_date: nil)
    @pluggy_item = pluggy_item
    @pluggy_provider = pluggy_provider
    @sync_start_date = sync_start_date
  end

  def import
    result = { accounts: 0, transactions: 0, investments: 0, imported: [], errors: [] }

    item_id = @pluggy_item.pluggy_item_id
    item = @pluggy_provider.get_item
    connector = item["connector"] || {}
    attention_reason = PluggyItem.attention_reason(item)

    # Item-scoped fetch (Pluggy investments are item-scoped, not account-scoped).
    investments_data = @pluggy_provider.get_investments
    result[:investments] = investments_data.size

    # Accounts + per-account banking transactions
    accounts_data = @pluggy_provider.get_accounts
    record_institution!(item_id, connector, accounts_data)
    @pluggy_item.name_after_institution!
    @pluggy_item.upsert_pluggy_snapshot!(accounts_data)
    result[:accounts] = accounts_data.size

    # Container pick is sticky across syncs (#investment_container_id) because
    # /accounts order is unstable.
    investment_account_ids = accounts_data.filter_map { |acc| acc["id"] if investment_account?(acc) }
    container_id = investment_container_id(investment_account_ids)

    # Only an account whose transactions are read below gets a snapshot, so
    # one Pluggy stopped listing, or whose read failed, has none to import
    # and does not count as read in this sync (see
    # PluggyAccount::Processor#process_banking).
    @pluggy_item.pluggy_accounts.update_all(raw_transactions_payload: nil)

    accounts_data.each do |acc|
      begin
        ensure_same_item!(item_id)
        pluggy_account = PluggyAccount.upsert_from_pluggy!(acc, pluggy_item: @pluggy_item, name: account_name(acc, accounts_data))

        transactions = @pluggy_provider.get_account_transactions(account_id: acc["id"], date_from: transactions_date_from(pluggy_account))
        pluggy_account.upsert_pluggy_transactions_snapshot!(transactions)
        result[:transactions] += transactions.size

        result[:imported] << pluggy_account.id
      rescue Provider::Pluggy::AuthenticationError, ItemChanged
        # Item-wide, not account-scoped: re-raise so the top-level rescue fires once.
        raise
      rescue => e
        # Isolate per-account failures so one bad account can't abort the whole
        # import. Mirrors EnableBanking/Lunchflow.
        result[:errors] << { account_id: acc["id"], error_class: e.class.name, error: e.message }
        DebugLogEntry.capture(
          category: "provider_sync_error",
          level: "warn",
          message: "Pluggy import failed for account #{acc['id']}; skipping and continuing with remaining accounts",
          source: self.class.name,
          provider_key: "pluggy",
          family: @pluggy_item.family,
          account_provider: pluggy_account&.account_provider,
          metadata: { account_id: acc["id"], pluggy_account_id: pluggy_account&.id, error_class: e.class.name, error: e.message }
        )
      end
    end

    ensure_same_item!(item_id)
    result[:imported].concat(import_reserved_balances!(accounts_data, attention_reason))
    prune_accounts_no_longer_reported(accounts_data) unless attention_reason
    import_investments!(investments_data, container_id, attention_reason, result, item_id)

    record_bank_login_status!(item, attention_reason)
    result.merge(success: result[:errors].empty?, accounts_failed: result[:errors].size)
  rescue Provider::Pluggy::AuthenticationError => e
    @pluggy_item.update!(status: :requires_update)
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "error",
      message: "Pluggy authentication failed for item #{@pluggy_item.id}; marking requires_update",
      source: self.class.name,
      provider_key: "pluggy",
      family: @pluggy_item.family,
      metadata: { pluggy_item_id: @pluggy_item.id, error_class: e.class.name, error: e.message }
    )
    raise
  end

  # The connection's Item ID was edited while this import was reading the
  # item it had before.
  class ItemChanged < StandardError; end

  # Pluggy names an account after the bank's legal entity or a product code
  # ("Nu Pagamentos S.A. - Instituição de Pagamento", "ultraviolet-black"),
  # which says little in a list of accounts. It is offered under its
  # connection and kind instead ("Nubank · Conta"), and one of several of the
  # same kind also carries the end of its number. A kind Pluggy does not name
  # keeps Pluggy's own name. Setup names an account it reads between syncs
  # the same way.
  def account_name(acc, accounts_data)
    kind = account_kind(acc)
    return if kind.nil? || @pluggy_item.name.blank?

    label = family_t("pluggy_items.account_names.#{kind}")
    if accounts_data.count { |other| account_kind(other) == kind } > 1
      ending = acc["number"].to_s.gsub(/\D/, "").last(4)
      label = "#{label} #{ending}" if ending.present?
    end
    "#{@pluggy_item.name} · #{label}"
  end

  private

    def account_kind(acc)
      case acc["type"].to_s.upcase
      when "CREDIT" then :card
      when "BANK" then acc["subtype"].to_s.upcase == "SAVINGS_ACCOUNT" ? :savings : :checking
      end
    end

    # Names the sync makes up are in the family's language, not the worker's.
    def family_t(key, **options)
      I18n.with_locale(@pluggy_item.family.locale.presence || I18n.default_locale) { I18n.t(key, **options) }
    end

    # The connector tells whether deleting the connection deletes its item at
    # Pluggy (PluggyItem#reconnectable?), so an import that read the item the
    # connection had before an Item ID edit stops here instead of saving it.
    def record_institution!(item_id, connector, accounts_data)
      @pluggy_item.with_lock do
        raise ItemChanged, I18n.t("pluggy_items.errors.item_changed_during_sync") unless @pluggy_item.pluggy_item_id == item_id

        @pluggy_item.update!(raw_institution_payload: connector, **institution_attributes(connector, accounts_data))
      end
    end

    # Checked again before each account write, so an edit saved after the
    # connector stops the old item's accounts from being written under the
    # new Item ID.
    def ensure_same_item!(item_id)
      raise ItemChanged, I18n.t("pluggy_items.errors.item_changed_during_sync") unless @pluggy_item.reload.pluggy_item_id == item_id
    end

    # Records whether the bank login needs the user, and the consent's end and
    # the bank's last update that PluggyItem#connection_warning reads. Each is
    # logged when it starts, not on every sync while it lasts.
    def record_bank_login_status!(item, attention_reason)
      warning_before = @pluggy_item.connection_warning&.dig(:code)
      @pluggy_item.update!(
        status: attention_reason ? :requires_update : :good,
        consent_expires_at: upstream_time(item["consentExpiresAt"]),
        upstream_updated_at: upstream_time(item["lastUpdatedAt"])
      )

      if attention_reason && @pluggy_item.saved_change_to_status?
        log_bank_login_status("Pluggy item #{@pluggy_item.id} needs the user (#{attention_reason}); marking requires_update", item, reason: attention_reason)
      end

      warning = @pluggy_item.connection_warning
      if warning && warning[:code] != warning_before
        log_bank_login_status("Pluggy item #{@pluggy_item.id} still updates but warns (#{warning[:code]})", item, reason: warning[:code], level: "info", category: "provider_sync_warning")
      end
    end

    def log_bank_login_status(message, item, reason:, level: "warn", category: "provider_sync_error")
      DebugLogEntry.capture(
        category: category,
        level: level,
        message: message,
        source: self.class.name,
        provider_key: "pluggy",
        family: @pluggy_item.family,
        metadata: {
          pluggy_item_id: @pluggy_item.id,
          reason: reason,
          item_status: item["status"],
          execution_status: item["executionStatus"],
          error_code: item.dig("error", "code"),
          consent_expires_at: item["consentExpiresAt"],
          last_updated_at: item["lastUpdatedAt"]
        }
      )
    end

    def upstream_time(value)
      Time.zone.parse(value.to_s) if value.present?
    rescue ArgumentError
      nil
    end

    # Where an account's transactions are read from: the sync's own window when
    # it has one, else shortly before the account's transactions were last
    # read and imported in full. That is tracked per account, not by the
    # item's last sync: a sync can complete while one account's read or
    # import failed. An account whose history was never imported, linked or
    # not, is read in full, since its snapshot is all the processor will
    # import when it is linked.
    def transactions_date_from(pluggy_account)
      return @sync_start_date.to_date if @sync_start_date.present?

      synced_at = pluggy_account.transactions_synced_at
      account = pluggy_account.current_account
      return if synced_at.nil? || account.nil? || !account.entries.where(source: "pluggy").exists?

      synced_at.to_date - TRANSACTIONS_LOOKBACK
    end

    # Every investment's movements, each tagged with its investment's id: a
    # Pluggy investment transaction does not name the investment it belongs to.
    # An investment whose movements cannot be read is left out of this sync's
    # snapshot; its holding is still imported.
    # Investments are item-scoped, so their snapshot attaches to ONE container
    # only, otherwise HoldingsProcessor re-imports the same rows under each
    # account and the balance multi-counts. The container is refreshed here,
    # not in the accounts loop, so one Pluggy stopped listing (kept because it
    # is linked) still gets today's positions. Investments may exist with no
    # investment-type account in /accounts; a synthesized, linkable container
    # holds them then, and is refreshed once they are all redeemed too. An
    # empty list proves nothing while the login needs the user.
    def import_investments!(investments_data, container_id, attention_reason, result, item_id)
      return if investments_data.empty? && attention_reason

      container =
        if container_id.present? && container_id != synthetic_investment_account_id
          @pluggy_item.pluggy_accounts.find_by(account_id: container_id)
        elsif investments_data.any?
          synthesize_investment_account!(investments_data)
        else
          @pluggy_item.pluggy_accounts.find_by(account_id: synthetic_investment_account_id)
        end
      return unless container

      # The holdings snapshot is what makes an investment known, so it is
      # saved only after the movements were read: a read cut short (a login
      # Pluggy stops accepting) leaves the new ones to be read in full.
      known_investment_ids = Array(container.raw_holdings_payload).filter_map { |investment| investment["id"] if investment.is_a?(Hash) }
      activities, complete, history_missing = investment_transactions(investments_data, container, known_investment_ids)
      # The reads above take a while: the Item ID is checked again before
      # what they returned is saved.
      ensure_same_item!(item_id)
      container.upsert_pluggy_holdings_snapshot!(investments_data)
      container.upsert_pluggy_activities_snapshot!(activities, complete: complete)
      # The investment is in the holdings snapshot now, so the next sync
      # would read it from the container's window: clearing the window has
      # every investment read in full instead.
      container.update!(last_activities_sync: nil) if history_missing
      result[:imported] << container.id unless result[:imported].include?(container.id)
    rescue Provider::Pluggy::AuthenticationError, ItemChanged
      raise
    rescue => e
      result[:errors] << { account_id: container_id || synthetic_investment_account_id, error_class: e.class.name, error: e.message }
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Pluggy investments could not be imported for item #{@pluggy_item.id}",
        source: self.class.name,
        provider_key: "pluggy",
        family: @pluggy_item.family,
        account_provider: container&.account_provider,
        metadata: { pluggy_item_id: @pluggy_item.id, container_id: container_id, error_class: e.class.name, error: e.message }
      )
    end

    # The movements of every investment, whether all of them could be read,
    # and whether one that had to be read in full could not be. One that
    # could not is skipped, and the container's window is not moved on, so
    # the next sync reads it again. The window moves on when the processor
    # has imported a snapshot read in full (PluggyAccount::Processor). An investment the last snapshot did not
    # list is read in full: the container's window says nothing about its
    # history.
    def investment_transactions(investments_data, container, known_investment_ids)
      # Movements read before and never imported (the sync died in between)
      # say nothing about what the account holds: everything is read in full.
      window_from = investment_transactions_date_from(container)
      window_from = nil if container.activities_fetch_pending?
      complete = true
      history_missing = false
      activities = investments_data.flat_map do |investment|
        date_from = investment["id"].in?(known_investment_ids) ? window_from : nil
        @pluggy_provider.get_investment_transactions(investment_id: investment["id"], date_from: date_from)
          .map { |transaction| transaction.to_h.merge("investmentId" => investment["id"]) }
      rescue Provider::Pluggy::AuthenticationError
        raise
      rescue Provider::Pluggy::Error => e
        complete = false
        history_missing ||= date_from.nil?
        DebugLogEntry.capture(
          category: "provider_sync_error",
          level: "warn",
          message: "Pluggy investment transactions could not be read for investment #{investment['id']}",
          source: self.class.name,
          provider_key: "pluggy",
          family: @pluggy_item.family,
          metadata: { investment_id: investment["id"], error_class: e.class.name, error_type: e.error_type }
        )
        []
      end
      [ activities, complete, history_missing ]
    end

    # As #transactions_date_from, from the last time the container's
    # movements were all read and imported. An investment account's history
    # counts as imported only once it holds Pluggy trades: its balance
    # valuations are there from the first sync.
    def investment_transactions_date_from(container)
      return @sync_start_date.to_date if @sync_start_date.present?

      synced_at = container.last_activities_sync
      account = container.current_account
      return if synced_at.nil? || account.nil? || !account.entries.where(source: "pluggy", entryable_type: "Trade").exists?

      synced_at.to_date - TRANSACTIONS_LOOKBACK
    end

    def investment_account?(acc)
      acc["type"].to_s.downcase == "investment"
    end

    # Sticky container pick: prefer the investment-type account already carrying
    # a non-empty snapshot, listed or not (#import_investments! refreshes it
    # either way), else the lexically-smallest id in /accounts. Returns nil
    # when there's no investment-type account (caller synthesizes).
    def investment_container_id(investment_account_ids)
      # raw_holdings_payload is encrypted, so the non-empty check runs in Ruby.
      existing = @pluggy_item.pluggy_accounts
        .where(account_type: "investment")
        .order(:account_id)
        .find { |account| Array(account.raw_holdings_payload).any? }
      return existing.account_id if existing
      investment_account_ids.min
    end

    # Accounts Pluggy no longer lists (closed at the bank, or the bank's data
    # re-shared under new ids) are deleted when nothing is linked to them, so
    # the setup wizard does not offer them, as SimpleFIN and Lunch Flow do. A
    # linked one is kept with its history and logged. An empty list proves
    # nothing (an expired consent returns no accounts), and neither does a
    # login that needs the user, so neither prunes.
    def prune_accounts_no_longer_reported(accounts_data)
      return if accounts_data.empty?

      reported_ids = accounts_data.map { |acc| acc["id"].to_s }
      missing = @pluggy_item.pluggy_accounts.includes(:account_provider)
        .where.not(account_id: reported_ids)
        .where.not("pluggy_accounts.account_id LIKE ?", "#{PluggyAccount::RESERVED_ID_PREFIX}%")
        .where.not(account_id: synthetic_investment_account_id)

      missing.each do |pluggy_account|
        if pluggy_account.account_provider.nil?
          pluggy_account.destroy!
        else
          DebugLogEntry.capture(
            category: "provider_sync_error",
            level: "warn",
            message: "Pluggy no longer lists linked account #{pluggy_account.id}; keeping it",
            source: self.class.name,
            provider_key: "pluggy",
            family: @pluggy_item.family,
            account_provider: pluggy_account.account_provider,
            metadata: { pluggy_account_id: pluggy_account.id }
          )
        end
      end
    end

    # Money a bank account sets aside (a Mercado Pago "Cofrinho", a goal box)
    # is reported under the account's bankData.reservedBalances, and on Open
    # Finance it is not part of the account's `balance`, which is only what is
    # available (docs.pluggy.ai, accounts). Each reserved balance with a name or
    # money in it becomes an account of its own, offered in the setup wizard
    # as savings, whose balance is the reserved amount. Pluggy reports no
    # movements for them.
    #
    # One its account no longer lists is gone at the bank: linked, it is set
    # to zero rather than left at its last amount; not linked, it is deleted,
    # so the setup wizard stops offering it. Nothing is concluded when the
    # account itself is missing, when it comes without a reservedBalances
    # list at all, or when the login needs the user (an expired consent lists
    # no accounts).
    def import_reserved_balances!(accounts_data, attention_reason)
      reported = accounts_data.flat_map do |acc|
        Array(acc.dig("bankData", "reservedBalances")).filter_map { |reserved| reserved_account_hash(acc, reserved) }
      end
      reported_ids = reported.map { |hash| hash["id"] }

      unless attention_reason
        listing_account_ids = accounts_data.filter_map { |acc| acc["id"].to_s if acc.dig("bankData", "reservedBalances").is_a?(Array) }
        @pluggy_item.pluggy_accounts.reserved_balances.includes(:account_provider).where.not(account_id: reported_ids).find_each do |gone|
          next unless (gone.raw_payload.presence || {})["reservedFrom"].to_s.in?(listing_account_ids)

          gone.account_provider.nil? ? gone.destroy! : gone.update!(current_balance: 0)
        end
      end

      reported.map { |hash| PluggyAccount.upsert_from_pluggy!(hash, pluggy_item: @pluggy_item).id }
    end

    def reserved_account_hash(acc, reserved)
      return unless reserved.is_a?(Hash) && reserved["identification"].present?

      # A reservation is one account in one currency: amounts Pluggy lists
      # in another are not added to it.
      amounts = Array(reserved["availableAmounts"]).select { |available| available.is_a?(Hash) }
      currency = amounts.first&.dig("currencyCode").presence || acc["currencyCode"]
      amount = amounts.sum { |available| available["currencyCode"].presence.in?([ nil, currency ]) ? available["amount"].to_d : 0 }
      account_id = "#{PluggyAccount::RESERVED_ID_PREFIX}#{reserved['identification']}"
      return if reserved["name"].blank? && amount.zero? && !@pluggy_item.pluggy_accounts.exists?(account_id: account_id)

      {
        "id" => account_id,
        # Named after the connection, which names the bank even when Pluggy
        # reports none.
        "name" => "#{@pluggy_item.name} · #{reserved['name'].presence || family_t('pluggy_items.reserved_balance_name')}",
        "type" => "BANK",
        "subtype" => "RESERVED_BALANCE",
        "balance" => amount,
        "currencyCode" => currency,
        "reservedFrom" => acc["id"]
      }
    end

    def synthetic_investment_account_id
      "synthetic-investment-#{@pluggy_item.id}"
    end

    # Synthesize a linkable investment container when /accounts has no
    # investment-type row. Stable per-item id so re-imports upsert the same row.
    def synthesize_investment_account!(investments_data)
      synthetic_hash = {
        "id" => synthetic_investment_account_id,
        "name" => "#{@pluggy_item.name} · #{family_t('pluggy_items.investments_account_name')}",
        "type" => "investment",
        "currencyCode" => investments_data.first&.dig("currencyCode").presence || PluggyAccount::DEFAULT_CURRENCY,
        "balance" => 0,
        "status" => "ACTIVE"
      }
      PluggyAccount.upsert_from_pluggy!(synthetic_hash, pluggy_item: @pluggy_item)
    end

    # The bank behind the connection, from Pluggy's connector. A Meu Pluggy
    # item's connector is Meu Pluggy itself, not the bank whose data the user
    # shared, so its bank comes from its accounts' bank code (PluggyItem::Bank);
    # without one it names no institution and the connection's own name stands
    # for the bank. The domain is a bare hostname, as
    # PluggyAdapter#institution_domain reads it.
    def institution_attributes(connector, accounts_data)
      if connector["id"].to_i == PluggyItem::MEU_PLUGGY_CONNECTOR_ID
        return PluggyItem::Bank.institution_attributes_for(accounts_data) ||
          { institution_name: nil, institution_url: nil, institution_domain: nil, institution_color: nil }
      end

      color = connector["primaryColor"].to_s.delete_prefix("#").presence
      {
        institution_name: connector["name"],
        institution_url: connector["institutionUrl"].presence,
        institution_domain: normalize_institution_domain(connector["institutionUrl"]),
        institution_color: color && "##{color}"
      }
    end

    # Bare hostname (e.g. "https://bank.example" → "bank.example"), mirroring
    # PluggyAdapter#institution_domain. Blank/invalid → nil.
    def normalize_institution_domain(url)
      return nil if url.blank?
      URI.parse(url).host&.gsub(/^www\./, "")
    rescue URI::InvalidURIError
      Rails.logger.warn("Invalid institution URL for PluggyItem #{@pluggy_item.id}: #{url}")
      nil
    end
end
