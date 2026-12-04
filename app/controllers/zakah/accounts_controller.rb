class Zakah::AccountsController < ApplicationController
  include ZakahFeatureGuardable
  include ZakahAccountForm

  before_action :set_accounts

  def edit
  end

  # Saves each account's answers through its validations, all or none. An
  # account the user can't open, or no longer sees, is rejected.
  def update
    choices = account_answers(:included, :asset_kind)
    accounts = @accounts.index_by(&:id)
    raise ActiveRecord::RecordNotFound if (choices.keys - accounts.keys).any?

    settings = choices.map do |account_id, answers|
      setting = @settings[account_id] || ZakahAccountSetting.new(user: Current.user, account: accounts.fetch(account_id))
      setting.assign_attributes(answers.slice(*answerable_fields(setting.account)))
      @settings[account_id] = setting
    end
    ZakahAccountSetting.transaction { settings.each(&:save!) }

    redirect_to zakah_path, notice: t(".saved")
  rescue ActiveRecord::RecordInvalid => error
    render_invalid_setting(error) { set_accounts }
  end

  private
    def set_accounts
      @rules = zakah_setting.rules
      @accounts = Current.user.accessible_accounts.visible.alphabetically.preload(:accountable).to_a
      @asset_accounts, @debt_accounts = @accounts.partition(&:asset?)
      @settings = ZakahAccountSetting.accessible_for(Current.user).where(account_id: @accounts.map(&:id))
                                     .index_by(&:account_id)
    end

    # Of those, the ones that apply to this account: a kind only where the
    # form offers one.
    def answerable_fields(account)
      Zakah::Classification.kind_choices(account).any? ? %w[included asset_kind] : %w[included]
    end
end
