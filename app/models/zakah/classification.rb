# Which of the madhab's asset rulings an account falls under.
module Zakah::Classification
  def self.ruling_key(account, _asset_kind)
    :depository if account.depository?
  end

  # The ruling's value (Zakah::Madhab lists the options), or nil while unknown.
  def self.treatment(account, asset_kind, rules)
    key = ruling_key(account, asset_kind)
    key && rules.assets.fetch(key).value
  end
end
