class ReimbursementEntry < ApplicationRecord
  belongs_to :reimbursement
  belongs_to :entry
  belongs_to :previous_category, class_name: "Category", optional: true

  enum :role, { outflow: "outflow", inflow: "inflow" }, validate: true
end
