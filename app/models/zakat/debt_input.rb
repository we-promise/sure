class Zakat::DebtInput < ApplicationRecord
  self.table_name = "zakat_debt_inputs"
  self.filter_attributes += %i[ownership_share remaining_attributable_principal eligible_principal evidence_reference]

  belongs_to :profile, class_name: "Zakat::Profile", foreign_key: :zakat_profile_id, inverse_of: :debt_inputs
  belongs_to :account

  validates :as_of, uniqueness: { scope: %i[zakat_profile_id account_id] }
  validates :evidence_reference, length: { maximum: 255 }

  validate do
    Zakat::Contract.validate_as_of(self)
    Zakat::Contract.validate_account_access(self)
    Zakat::Contract.validate_currency(self, :currency)
    Zakat::Contract.validate_decimal(self, :ownership_share, precision: 9, scale: 8, max: Zakat::Contract::ONE)
    %i[remaining_attributable_principal eligible_principal].each do |attribute|
      Zakat::Contract.validate_decimal(self, attribute, precision: 19, scale: 4)
    end
    validate_principal if errors.empty?
  end

  private
    def validate_principal
      unless account.liability? && Zakat::Contract::LIABILITY_TYPES.include?(account.accountable_type)
        errors.add(:account, :invalid)
        return
      end

      if eligible_principal && (!remaining_attributable_principal || eligible_principal > remaining_attributable_principal)
        errors.add(:eligible_principal, :invalid)
      end
      return unless remaining_attributable_principal

      balance = account.balances.find_by(date: as_of, currency: account.currency)
      valid = balance && currency == balance.currency && ownership_share &&
        remaining_attributable_principal <= balance.end_balance * ownership_share
      errors.add(:remaining_attributable_principal, :invalid) unless valid
    end
end
