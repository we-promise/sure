class Zakat::Profile < ApplicationRecord
  self.table_name = "zakat_profiles"

  belongs_to :user
  has_many :date_inputs, class_name: "Zakat::DateInput", foreign_key: :zakat_profile_id, inverse_of: :profile
  has_many :asset_inputs, class_name: "Zakat::AssetInput", foreign_key: :zakat_profile_id, inverse_of: :profile
  has_many :debt_inputs, class_name: "Zakat::DebtInput", foreign_key: :zakat_profile_id, inverse_of: :profile

  validates :input_revision, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate do
    Zakat::Contract.validate_currency(self, :reporting_currency, optional: true)
    errors.add(:user, :invalid) if Current.user && Current.user != user
  end
end
