class UsersController < ApplicationController
  before_action :set_user
  before_action :ensure_admin, only: %i[reset reset_with_sample_data]

  def resend_confirmation_email
    if @user.resend_confirmation_email
      redirect_to settings_profile_path, notice: t(".success")
    else
      redirect_to settings_profile_path, alert: t(".no_pending_change")
    end
  end

  def update
    @user = Current.user
    return if admin_family_change_requested? && !ensure_admin

    if email_changed?
      if @user.initiate_email_change(user_params[:email])
        if Rails.application.config.app_mode.self_hosted? && !Setting.require_email_confirmation
          handle_redirect(t(".success"))
        else
          redirect_to settings_profile_path, notice: t(".email_change_initiated")
        end
      else
        error_message = @user.errors.any? ? @user.errors.full_messages.to_sentence : t(".email_change_failed")
        redirect_to settings_profile_path, alert: error_message
      end
    else
      was_ai_enabled = @user.ai_enabled
      # Lives in the preferences JSON, written under a row lock so concurrent
      # preference writes aren't lost, rather than through update below.
      @user.update_show_balance_updates(user_params[:show_balance_updates]) if user_params.key?(:show_balance_updates)
      if @user.update(user_params.except(:redirect_to, :delete_profile_image, :show_balance_updates))
        @user.profile_image.purge if should_purge_profile_image?

        # Add a special notice if AI was just enabled or disabled
        notice = if !was_ai_enabled && @user.ai_enabled
          "AI Assistant has been enabled successfully."
        elsif was_ai_enabled && !@user.ai_enabled
          "AI Assistant has been disabled."
        else
          t(".success")
        end

        respond_to do |format|
          format.html { handle_redirect(notice) }
          format.json { head :ok }
        end
      else
        respond_to do |format|
          format.html { redirect_to settings_profile_path, alert: @user.errors.full_messages.to_sentence }
          format.json { render json: { errors: @user.errors.full_messages }, status: :unprocessable_entity }
        end
      end
    end
  end

  def reset
    FamilyResetJob.perform_later(Current.family)
    redirect_to settings_profile_path, notice: t(".success")
  end

  def reset_with_sample_data
    FamilyResetJob.perform_later(Current.family, load_sample_data_for_email: @user.email)
    redirect_to settings_profile_path, notice: t(".success")
  end

  def destroy
    if @user.deactivate
      Current.session.destroy
      redirect_to root_path, notice: t(".success")
    else
      redirect_to settings_profile_path, alert: @user.errors.full_messages.to_sentence
    end
  end

  def rule_prompt_settings
    @user.update!(rule_prompt_settings_params)
    redirect_back_or_to settings_profile_path
  end

  private
    def handle_redirect(notice)
      case user_params[:redirect_to]
      when "onboarding_preferences"
        redirect_to preferences_onboarding_path
      when "home"
        redirect_to root_path
      when "preferences"
        redirect_to settings_preferences_path, notice: notice
      when "tools", "goals"
        redirect_to tools_onboarding_path
      when "trial"
        redirect_to trial_onboarding_path
      when "appearance"
        redirect_to settings_appearance_path, notice: notice
      when "ai_prompts"
        redirect_to settings_ai_prompts_path, notice: notice
      when "chats"
        redirect_to chats_path, notice: notice
      when "back"
        redirect_back_or_to settings_profile_path, notice: notice
      else
        redirect_to settings_profile_path, notice: notice
      end
    end

    def should_purge_profile_image?
      user_params[:delete_profile_image] == "1" &&
        user_params[:profile_image].blank?
    end

    def email_changed?
      user_params[:email].present? && user_params[:email] != @user.email
    end

    def rule_prompt_settings_params
      params.require(:user).permit(:rule_prompt_dismissed_at, :rule_prompts_disabled)
    end

    def user_params
      family_attrs = [ :name, :currency, :country, :date_format, :timezone, :locale, :month_start_day, :id ]
      if Current.user.admin?
        family_attrs.push(:personal_budgets, :household_budget_enabled, :investment_contributions_as_spending, :manual_reconciliation) # Needed for updating existing family
        family_attrs.push(:moniker, :default_account_sharing, :risk_free_rate_percent)
        family_attrs << { enabled_currencies: [] }
        family_attrs.push(:follow_country_for_investment_subtypes, { investment_subtype_regions: [] })
      end

      params.require(:user).permit(
        :first_name, :last_name, :email, :profile_image, :redirect_to, :delete_profile_image, :onboarded_at,
        :show_sidebar, :default_period, :default_account_order, :show_ai_sidebar, :ai_enabled, :theme, :set_onboarding_preferences_at, :set_onboarding_goals_at, :locale,
        :rule_prompts_disabled, :show_balance_updates,
        family_attributes: family_attrs,
        goals: []
      )
    end

    def set_user
      @user = Current.user
    end

    def admin_family_change_requested?
      family_attrs = params.dig(:user, :family_attributes)
      return false if family_attrs.blank?

      moniker_changed = family_attrs[:moniker].present? && family_attrs[:moniker] != Current.family.moniker
      sharing_changed = family_attrs[:default_account_sharing].present? && family_attrs[:default_account_sharing] != Current.family.default_account_sharing
      enabled_currencies_changed = family_attrs.key?(:enabled_currencies)
      investment_subtype_regions_changed = family_attrs.key?(:investment_subtype_regions) || family_attrs.key?(:follow_country_for_investment_subtypes)
      personal_budgets_changed = family_attrs.key?(:personal_budgets)
      household_budget_enabled_changed = family_attrs.key?(:household_budget_enabled)
      investment_contributions_as_spending_changed = family_attrs.key?(:investment_contributions_as_spending)
      manual_reconciliation_changed = family_attrs.key?(:manual_reconciliation)

      moniker_changed || sharing_changed || enabled_currencies_changed || investment_subtype_regions_changed || personal_budgets_changed || household_budget_enabled_changed ||
        investment_contributions_as_spending_changed || manual_reconciliation_changed
    end

    def ensure_admin
      return true if Current.user.admin?

      redirect_to settings_profile_path, alert: I18n.t("users.reset.unauthorized")
      false
    end
end
