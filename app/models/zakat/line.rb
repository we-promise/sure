module Zakat
  # One row of the zakat breakdown.
  # treatment: :zakatable | :exempt | :deductible | :needs_answer
  # amount: Money in the account's own currency, or nil
  Line = Data.define(:account, :label, :treatment, :amount, :reason, :question_key, :evidence)
end
