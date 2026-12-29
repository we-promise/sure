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

  before_action :refuse_amounts_with_too_many_decimals, only: [ :create, :update ]

  def update
    # The update saves more than once (locks), which clears saved_changes, so
    # compare the limit before and after instead.
    @available_credit_before = @account.accountable&.available_credit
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
    # The card's amounts are stored with CreditCard::AMOUNT_DECIMALS decimals.
    # The money field refuses more in the browser; a form sent without it (no
    # JavaScript, a direct request) would have them rounded when saved, so it
    # is refused here too. Provider syncs do not come through here.
    AMOUNT_FIELDS = %i[available_credit credit_limit minimum_payment minimum_payment_floor annual_fee].freeze

    def refuse_amounts_with_too_many_decimals
      submitted = params.dig(:account, :accountable_attributes)
      return unless submitted.respond_to?(:key?)

      fields = AMOUNT_FIELDS.select { |field| too_many_decimals?(submitted[field]) }
      return if fields.empty?

      message = t("shared.money_field.above_max_decimals", count: CreditCard::AMOUNT_DECIMALS)
      @error_message = fields.map { |field| "#{CreditCard.human_attribute_name(field)}: #{message}" }.join(" ")
      # The form comes back with what was typed, not saved: the card's amounts
      # as entered (see the form), the name, the currency and the rest.
      if action_name == "create"
        @account = rebuilt_account_from_submission
        set_link_options
        render :new, status: :unprocessable_entity
      else
        @account.assign_attributes(account_params.except(:return_to, :balance, :opening_balance_date, :cost_basis_method))
        render :edit, status: :unprocessable_entity
      end
    end

    # Compared as a decimal, so an exponent ("1e-25") is not taken for a
    # whole number.
    def too_many_decimals?(value)
      amount = BigDecimal(value.to_s.strip, exception: false)
      amount.present? && amount.finite? && amount.round(CreditCard::AMOUNT_DECIMALS) != amount
    end

    def update_enable_banking_settings
      eb_params = params.permit(account: { enable_banking: [ :treat_balance_as_available_credit ] })
        .dig(:account, :enable_banking)
      return if eb_params.blank?

      update_provider_setting(
        provider_type: "EnableBankingAccount",
        attribute: :treat_balance_as_available_credit,
        value: ActiveModel::Type::Boolean.new.cast(eb_params[:treat_balance_as_available_credit])
      ) do |provider_account|
        # Re-sync so the balance is reinterpreted right away instead of on the next scheduled sync
        provider_account.enable_banking_item.sync_later
      end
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
      limit_changed = provider_account.treat_balance_as_available_credit? &&
        @account.accountable.reload.available_credit != @available_credit_before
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
