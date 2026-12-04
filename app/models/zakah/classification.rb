# Which of the madhab's asset rulings an account falls under. Retirement plans
# and crypto are classified by their type; other Investment, Property and
# OtherAsset accounts by the kind the user gives them.
module Zakah::Classification
  # Every tax-deferred subtype is a retirement or pension plan; the rest are
  # retirement plans taxed another way. tax_exempt and tax_advantaged can't be
  # used whole: they also hold ISAs, TFSAs, 529s and HSAs.
  PENSION_SUBTYPES = (
    Investment::SUBTYPES.select { |_, meta| meta[:tax_treatment] == :tax_deferred }.keys +
    %w[roth_401k roth_ira nps apy epf]
  ).freeze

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

  def self.pension?(account) = account.investment? && PENSION_SUBTYPES.include?(account.subtype)

  def self.kind_key(asset_kind)
    asset_kind.to_sym if asset_kind.present? && UNCLASSIFIED_KINDS.exclude?(asset_kind)
  end
  private_class_method :kind_key
end
