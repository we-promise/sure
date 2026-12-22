class AddNonnegativeWeightCheckToSecurityConstituents < ActiveRecord::Migration[8.1]
  # Bulk inserts skip the model's validation, and a negative weight would make
  # the listed share of a long-only fund negative. NaN passes `>= 0` in
  # PostgreSQL, which sorts it above every number, so it is refused by name.
  # Zero and unknown stay valid.
  def change
    add_check_constraint :security_constituents, "weight IS NULL OR (weight >= 0 AND weight <> 'NaN')",
      name: "chk_security_constituents_weight_nonnegative"
  end
end
