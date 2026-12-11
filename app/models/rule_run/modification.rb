class RuleRun::Modification < ApplicationRecord
  self.table_name = "rule_run_modifications"
  self.primary_key = [ :rule_run_id, :transaction_id ]

  belongs_to :rule_run
end
