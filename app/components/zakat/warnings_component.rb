class Zakat::WarningsComponent < ApplicationComponent
  ACCOUNT_FIXES = %i[unclassified_asset unclassified_receivable missing_installment].freeze
  PRICE_FIXES = %i[needs_price stale_metal_price].freeze
  SETTINGS_FIXES = %i[hawl_start_estimated missing_history].freeze

  attr_reader :result

  def initialize(result:)
    @result = result
  end

  def render?
    result.warnings.any?
  end

  def account_name(warning)
    return unless warning.account_id

    (result.lines + result.deductions).find { |l| l.account_id == warning.account_id }&.account_name
  end

  def fix_path(warning)
    if ACCOUNT_FIXES.include?(warning.code) && warning.account_id
      helpers.edit_zakat_account_setting_path(warning.account_id)
    elsif PRICE_FIXES.include?(warning.code)
      helpers.zakat_metal_prices_path
    elsif SETTINGS_FIXES.include?(warning.code)
      helpers.edit_zakat_profile_path
    end
  end

  def modal?(warning)
    ACCOUNT_FIXES.include?(warning.code) && warning.account_id
  end
end
