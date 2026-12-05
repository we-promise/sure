class Zakat::AssetInput < ApplicationRecord
  self.table_name = "zakat_asset_inputs"
  self.filter_attributes += %i[ownership_share entrusted_amount prohibited_remaining_amount other_approved_exclusion_amount]

  belongs_to :profile, class_name: "Zakat::Profile", foreign_key: :zakat_profile_id, inverse_of: :asset_inputs
  belongs_to :account

  validates :as_of, uniqueness: { scope: %i[zakat_profile_id account_id component_key] }
  validates :component_key, inclusion: { in: %w[cash asset_value] }
  validates :classification, inclusion: { in: Zakat::Contract::CLASSIFICATIONS }
  validates :purpose, inclusion: { in: Zakat::Contract::PURPOSES }
  validates :ownership_status, inclusion: { in: Zakat::Contract::OWNERSHIP }

  validate do
    Zakat::Contract.validate_as_of(self)
    Zakat::Contract.validate_account_access(self)
    Zakat::Contract.validate_currency(self, :currency)
    Zakat::Contract.validate_decimal(self, :ownership_share, precision: 9, scale: 8, max: Zakat::Contract::ONE)
    Zakat::Contract::EXCLUSIONS.each_value do |attribute|
      Zakat::Contract.validate_decimal(self, attribute, precision: 19, scale: 4)
    end
    validate_component unless errors.include?(:account)
    validate_share
    validate_exclusions if errors.empty?
  end

  def self.component_for(account)
    %w[Depository Investment].include?(account.accountable_type) ? "cash" : "asset_value" if account.asset?
  end

  private
    def validate_component
      errors.add(:component_key, :invalid) unless account && component_key == self.class.component_for(account)
      return if purpose == "unknown"

      valid = Zakat::Contract::PURPOSE_CLASSIFICATIONS[purpose] == classification
      valid &&= (purpose == "owned_savings") == (component_key == "cash")
      errors.add(:purpose, :invalid) unless valid
    end

    def validate_share
      share = Zakat::Contract.decimal(read_attribute_before_type_cast(:ownership_share))
      valid = case ownership_status
      when "confirmed" then share == 1
      when "third_party" then share == 0
      when "joint_confirmed" then share && share.positive? && share < 1
      when "unknown" then share.nil?
      end
      errors.add(:ownership_share, :invalid) unless valid
    end

    def validate_exclusions
      amounts = Zakat::Contract::EXCLUSIONS.values.filter_map { |attribute| public_send(attribute) }
      return unless amounts.any?(&:positive?)

      balance = account.balances.find_by(date: as_of, currency: account.currency)
      source = balance&.end_cash_balance if component_key == "cash"
      valid = source && currency == balance.currency && ownership_share && amounts.sum <= source * ownership_share
      errors.add(:base, :invalid) unless valid
    end
end
