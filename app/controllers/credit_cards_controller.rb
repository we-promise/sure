class CreditCardsController < ApplicationController
  include AccountableResource

  permitted_accountable_attributes(
    :id,
    :available_credit,
    :credit_limit,
    :minimum_payment,
    :minimum_payment_percent,
    :minimum_payment_floor,
    :apr,
    :intro_apr_expires_on,
    :after_intro_apr,
    :annual_fee,
    :expiration_date,
    :statement_close_day,
    :due_day,
    :due_days_after_close,
    :day_count_convention
  )

  def update
    # The update saves more than once (locks), which clears saved_changes, so
    # compare the limit before and after instead.
    @available_credit_before = @account.accountable&.available_credit
    @credit_limit_before = @account.accountable&.credit_limit
    super
    # Only apply provider settings once the account update succeeded; a failed
    # update renders :edit and must not persist the flag.
    if account_updated?
      update_enable_banking_settings
      update_lunchflow_settings
      update_simplefin_settings
      update_sophtron_settings
    end
  end

  private
    def update_enable_banking_settings
      provider_account = @account.provider_account_for("EnableBankingAccount")
      return unless provider_account.present?

      eb_params = params.permit(account: { enable_banking: [ :treat_balance_as_available_credit ] })
        .dig(:account, :enable_banking)
      if eb_params&.key?(:treat_balance_as_available_credit)
        provider_account.update!(
          treat_balance_as_available_credit: ActiveModel::Type::Boolean.new.cast(eb_params[:treat_balance_as_available_credit])
        )
      end

      flag_changed = provider_account.saved_change_to_treat_balance_as_available_credit?
      confirmed = provider_account.treat_balance_as_available_credit? && confirm_enable_banking_credit_limit!
      limit_changed = provider_account.treat_balance_as_available_credit? && (
        @account.accountable.reload.credit_limit != @credit_limit_before ||
        @account.accountable.available_credit != @available_credit_before
      )
      # Re-sync so the balance is reinterpreted right away instead of on the next scheduled sync
      provider_account.enable_banking_item.sync_later if flag_changed || limit_changed || confirmed
    end

    # Submitting a positive Credit limit is an explicit confirmation, even when
    # the value did not change and the form saved no other change to lock.
    def confirm_enable_banking_credit_limit!
      submitted = params.dig(:account, :accountable_attributes, :credit_limit)
      return false if submitted.blank? || submitted.to_d <= 0

      card = @account.accountable
      return false unless card

      locks = (card.locked_attributes || {}).except("legacy_available_credit_unconfirmed")
      had_unconfirmed = card.locked_attributes&.key?("legacy_available_credit_unconfirmed")
      had_retained = card.provider_credit_limit.present?
      new_locks = locks.merge("credit_limit" => Time.current.iso8601)
      return false if new_locks == card.locked_attributes && !had_unconfirmed && !had_retained

      card.update!(locked_attributes: new_locks, provider_credit_limit: nil)
      had_unconfirmed || had_retained
    end

    # In available-credit mode the debt is read from the card's limit (its
    # Available credit field), so a new limit needs a resync just as toggling
    # the flag does. One sync covers both. A form without the flag keeps it.
    def update_lunchflow_settings
      provider_account = @account.provider_account_for("LunchflowAccount")
      return unless provider_account.present?

      lunchflow_params = params.permit(account: { lunchflow: [ :treat_balance_as_available_credit ] })
        .dig(:account, :lunchflow)
      if lunchflow_params&.key?(:treat_balance_as_available_credit)
        provider_account.update!(
          treat_balance_as_available_credit: ActiveModel::Type::Boolean.new.cast(lunchflow_params[:treat_balance_as_available_credit])
        )
      end

      flag_changed = provider_account.saved_change_to_treat_balance_as_available_credit?
      limit_changed = provider_account.treat_balance_as_available_credit? && (
        @account.accountable.reload.credit_limit != @credit_limit_before ||
        @account.accountable.available_credit != @available_credit_before
      )
      provider_account.lunchflow_item.sync_later if flag_changed || limit_changed
    end

    def update_simplefin_settings
      simplefin_params = params.permit(account: { simplefin: [ :balance_sign_override ] })
        .dig(:account, :simplefin)
      return if simplefin_params.blank?

      override = simplefin_params[:balance_sign_override]
      override = nil unless override.in?(%w[credit debt])

      update_provider_setting(
        provider_type: "SimplefinAccount",
        attribute: :balance_sign_override,
        value: override
      ) { |provider_account| provider_account.simplefin_item.sync_later }
    end

    def update_sophtron_settings
      sophtron_params = params.permit(account: { sophtron: [ :balance_sign_override ] })
        .dig(:account, :sophtron)
      return if sophtron_params.blank?

      override = sophtron_params[:balance_sign_override]
      override = nil unless override.in?(%w[credit debt])

      provider_account = @account.provider_account_for("SophtronAccount")
      return unless provider_account.present?

      provider_account.apply_balance_sign_override!(override)
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to apply Sophtron balance sign override",
        source: "CreditCardsController#update_sophtron_settings",
        provider_key: "sophtron",
        family: Current.family,
        account: @account,
        account_provider: provider_account&.account_provider,
        metadata: { error_class: e.class.name, error_message: e.message, balance_sign_override: override }
      )
      flash.delete(:notice)
      flash[:alert] = t("credit_cards.update.sophtron_balance_sign_error")
    end

    def update_provider_setting(provider_type:, attribute:, value:)
      provider_account = @account.provider_account_for(provider_type)
      return unless provider_account.present?

      provider_account.update!(attribute => value)
      yield provider_account if provider_account.saved_change_to_attribute?(attribute)
    end
end
