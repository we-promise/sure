module Zakat::ReasonCodes
  PURPOSE_EXCLUSIONS = {
    [ "personal_use", "personal_asset" ] => :personal_use_excluded,
    [ "rental", "rental_asset" ] => :rental_asset_excluded,
    [ "operating", "operating_asset" ] => :operating_asset_excluded
  }.freeze
end
