# frozen_string_literal: true

require "test_helper"

class CoverflexItem::ImporterTest < ActiveSupport::TestCase
  class FakeCoverflex
    def refresh_session!
      { token: "new-access", refresh_token: "new-refresh" }.to_json
    end

    def get_pockets
      [
        {
          id: "meal-pocket-1",
          type: "MEAL",
          balance: { amount: 12345, currency: "EUR" }
        },
        {
          id: "wellbeing-pocket-1",
          type: "wellbeing",
          balance: { amount: 5000, currency: "EUR" }
        }
      ]
    end

    def get_movements(pocket_id:)
      raise "unexpected pocket" unless pocket_id == "meal-pocket-1"

      [
        {
          id: "purchase-1",
          status: "COMPLETED",
          is_debit: true,
          amount: { amount: 1250, currency: "EUR" },
          executed_at: "2026-12-01T10:00:00Z",
          description: "Lunch"
        }
      ]
    end
  end

  setup do
    @item = CoverflexItem.create!(
      family: families(:empty),
      name: "Work meal wallet",
      email: "person@example.com",
      session_blob: { token: "old-access", refresh_token: "old-refresh" }.to_json
    )
  end

  test "imports only meal pockets and persists the returned token rotation" do
    result = CoverflexItem::Importer.new(@item, provider: FakeCoverflex.new).import

    assert result[:success]
    assert_equal 1, result[:accounts_created]
    assert_equal 1, result[:transactions_imported]
    assert_equal [ "meal-pocket-1" ], @item.coverflex_accounts.pluck(:account_id)

    account = @item.coverflex_accounts.sole
    assert_equal "EUR", account.currency
    assert_equal BigDecimal("123.45"), account.current_balance
    assert_equal "purchase-1", account.raw_transactions_payload.sole["id"]
    assert_equal "new-refresh", JSON.parse(@item.reload.session_blob)["refresh_token"]
  end

  test "merges fresh movements with the existing snapshot by stable movement ID" do
    account = @item.coverflex_accounts.create!(
      account_id: "meal-pocket-1",
      name: "Meal wallet",
      currency: "EUR",
      current_balance: 100,
      raw_transactions_payload: [ { id: "older-purchase", description: "Older lunch" } ]
    )

    CoverflexItem::Importer.new(@item, provider: FakeCoverflex.new).import

    movements = account.reload.raw_transactions_payload
    assert_equal %w[older-purchase purchase-1], movements.map { |movement| movement["id"] }.sort
  end
end
