# Purchases for purchase tests.
module PurchaseTestHelper
  # The allegro_matched fixture, linked to the transaction it paid.
  def linked_fixture_purchase(transaction = transactions(:one))
    purchases(:allegro_matched).tap { _1.update!(linked_transaction: transaction, matched_at: Time.current) }
  end
end
