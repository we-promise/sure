module BondPositionsTestHelper
  # A fixed-coupon bond and its purchase entry, as BondPositionsController#create books them.
  def create_bond_position(account:, **attributes)
    account.bond_positions.build({
      purchased_on: Date.current - 10.days,
      amount: 1000,
      subtype: "fixed_coupon",
      interest_rate: 4,
      term_months: 12,
      coupon_frequency: "semi_annual"
    }.merge(attributes)).tap(&:save_with_purchase_entry!)
  end
end
