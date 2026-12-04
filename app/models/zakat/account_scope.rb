# The accounts that enter one user's zakat, with that user's settings.
# Never takes ids from request params: always the signed-in user.
class Zakat::AccountScope
  Entry = Data.define(:account, :setting, :ownership_pct)

  def initialize(user)
    @user = user
  end

  def accounts
    Account.visible
           .accessible_by(@user)
           .included_in_finances_for(@user)
           .where(family_id: @user.family_id)
  end

  def entries
    list = accounts.includes(:accountable).to_a
    settings = @user.zakat_account_settings.where(account_id: list.map(&:id)).index_by(&:account_id)

    list.map do |account|
      setting = settings[account.id]
      pct = setting ? setting.effective_ownership_pct : Zakat::AccountSetting.default_ownership_pct(account, @user)
      Entry.new(account: account, setting: setting, ownership_pct: pct)
    end
  end
end
