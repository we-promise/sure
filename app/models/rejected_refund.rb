# A refund suggestion the user turned down. Refund suggestions skip these
# pairs, so the same pair is never offered again.
class RejectedRefund < ApplicationRecord
  belongs_to :inflow_transaction, class_name: "Transaction"
  belongs_to :outflow_transaction, class_name: "Transaction"
end
