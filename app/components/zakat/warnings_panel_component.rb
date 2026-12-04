class Zakat::WarningsPanelComponent < ApplicationComponent
  attr_reader :warnings

  def initialize(warnings:)
    @warnings = warnings
  end

  def fix_path(warning)
    if %i[unclassified_asset unclassified_receivable missing_installment].include?(warning.code.to_sym) && warning.account_id.present?
      helpers.edit_zakat_account_setting_path(warning.account_id)
    elsif %i[needs_price stale_metal_price].include?(warning.code.to_sym)
      helpers.zakat_metal_prices_path
    end
  end

  def fix_label(warning)
    if fix_path(warning) == helpers.zakat_metal_prices_path
      I18n.t("zakat.show.warnings.fix_prices")
    else
      I18n.t("zakat.show.warnings.fix_account")
    end
  end
end
