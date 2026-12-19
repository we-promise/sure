# One line of a purchase: what was bought, how many, for how much, and in which category.
# amount is the line's total after its discount.
class PurchaseItem < ApplicationRecord
  belongs_to :purchase, inverse_of: :items
  belongs_to :category, optional: true

  validates :name, presence: true

  # The line's total before its discount, as the receipt prints it. The discount makes a refund
  # line's negative amount smaller (ReceiptScan::Extraction.net), so a refund stays negative after
  # it; a refund the discount took to zero reads as a sale.
  def gross_amount
    return amount if amount.nil? || discount.nil? || discount.zero?

    amount.negative? ? amount - discount : amount + discount
  end
end
