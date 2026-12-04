class Zakah::AccountsController < ApplicationController
  include ZakahFeatureGuardable

  before_action :set_accounts

  def edit
  end

  # Saves each account's answers through its validations, all or none. An
  # account the user can't open, or no longer sees, is rejected.
  def update
    choices = account_choices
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
    # Access was revoked after the form loaded: as for any account the user
    # can't open, nothing about it is shown.
    raise ActiveRecord::RecordNotFound if error.record.errors.of_kind?(:account, :inaccessible)

    set_accounts
    @invalid_setting = error.record
    render :edit, status: :unprocessable_entity
  end

  private
    def set_accounts
      @rules = zakah_setting.rules
      @accounts = Current.user.accessible_accounts.visible.alphabetically.preload(:accountable).to_a
      @asset_accounts, @debt_accounts = @accounts.partition(&:asset?)
      @settings = ZakahAccountSetting.accessible_for(Current.user).where(account_id: @accounts.map(&:id))
                                     .index_by(&:account_id)
    end

    # The columns this form writes; the rest of the row belongs to other forms.
    def account_choices
      accounts = params[:accounts]
      return {} unless accounts.is_a?(ActionController::Parameters)

      accounts.permit(accounts.keys.index_with { %i[included asset_kind] }).to_h
    end

    # Of those, the ones that apply to this account: a kind only where the
    # form offers one.
    def answerable_fields(account)
      Zakah::Classification.kind_choices(account).any? ? %w[included asset_kind] : %w[included]
    end
end
