# Which of the madhab's asset rulings an account falls under. Retirement plans
# and crypto are classified by their type; other Investment, Property and
# OtherAsset accounts by the kind the user gives them.
module Zakah::Classification
  # Other tax-exempt and tax-advantaged subtypes include ISAs, TFSAs, 529s and HSAs.
  PENSION_EXCEPTIONS = %w[roth_401k roth_ira nps apy epf].freeze

  # Kinds a user can pick that don't say how zakah applies.
  UNCLASSIFIED_KINDS = %w[unknown other].freeze

  # nil for a liability, and for an asset whose kind is missing or unclassified.
  def self.ruling_key(account, asset_kind)
    case account.accountable_type
    when "Depository" then :depository
    when "Vehicle" then :vehicle
    when "Crypto" then :crypto
    # A retirement plan stays under review whatever kind it was given.
    when "Investment" then pension?(account) ? :pension : kind_key(asset_kind)
    when "Property", "OtherAsset" then kind_key(asset_kind)
    end
  end

  # The ruling's value (Zakah::Madhab lists the options), or nil while unknown.
  def self.treatment(account, asset_kind, rules)
    key = ruling_key(account, asset_kind)
    key && rules.assets.fetch(key).value
  end

  # The kinds the accounts form offers; none where the type decides.
  def self.kind_choices(account)
    pension?(account) ? [] : ZakahAccountSetting::ASSET_KINDS.fetch(account.accountable_type, [])
  end

  def self.pension?(account)
    account.investment? && (account.tax_treatment == :tax_deferred || PENSION_EXCEPTIONS.include?(account.subtype))
  end

  def self.kind_key(asset_kind)
    asset_kind.to_sym if asset_kind.present? && UNCLASSIFIED_KINDS.exclude?(asset_kind)
  end
  private_class_method :kind_key
end
