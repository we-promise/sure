require "test_helper"
require Rails.root.join("db/migrate/20261208000000_add_credit_limit_provenance_to_credit_cards")

# The provider stores credit limits as decimal(19,4). The card's mirrored
# credit_limit must share that range, or a large provider limit overflows the
# column and rolls back the balance update that inferred it.
class AddCreditLimitProvenanceToCreditCardsMigrationTest < ActiveSupport::TestCase
  teardown { CreditCard.reset_column_information }

  test "credit_limit uses the provider's decimal range" do
    migrate(:down)
    migrate(:up)

    column = connection.columns(:credit_cards).find { |c| c.name == "credit_limit" }
    assert_equal "numeric(19,4)", column.sql_type
  end

  private
    def connection = ActiveRecord::Base.connection

    def migrate(direction)
      ActiveRecord::Migration.suppress_messages { AddCreditLimitProvenanceToCreditCards.new.migrate(direction) }
      CreditCard.reset_column_information
    end
end
