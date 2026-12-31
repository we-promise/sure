# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261230120000_lock_existing_manual_credit_limits")

class LockExistingManualCreditLimitsMigrationTest < ActiveSupport::TestCase
  setup do
    @manual = credit_card(credit_limit: 12_000)
    @already_locked = credit_card(credit_limit: 8_000, locked_attributes: { "credit_limit" => "2026-12-01T00:00:00.000Z" })
    @from_provider = credit_card(credit_limit: 10_000)
    @no_limit = credit_card(credit_limit: nil)
    @from_provider.data_enrichments.create!(attribute_name: "credit_limit", source: "enable_banking", value: "10000")
  end

  test "locks a pre-upgrade manual limit that has no provider history" do
    run_migration

    assert @manual.reload.locked?(:credit_limit)
  end

  test "leaves an existing lock and its timestamp untouched" do
    run_migration

    assert_equal({ "credit_limit" => "2026-12-01T00:00:00.000Z" }, @already_locked.reload.locked_attributes)
  end

  test "leaves a provider-derived limit unlocked so the provider can keep revising it" do
    run_migration

    assert_not @from_provider.reload.locked?(:credit_limit)
  end

  test "leaves a card with no limit alone" do
    run_migration

    assert_empty @no_limit.reload.locked_attributes
  end

  test "keeps locks that were already present alongside other attributes" do
    card = credit_card(credit_limit: 5_000, locked_attributes: { "apr" => "2026-11-01T00:00:00.000Z" })

    run_migration

    assert_equal "2026-11-01T00:00:00.000Z", card.reload.locked_attributes["apr"]
    assert card.locked?(:credit_limit)
  end

  private
    def credit_card(credit_limit:, locked_attributes: {})
      CreditCard.create!(credit_limit: credit_limit, locked_attributes: locked_attributes)
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages { LockExistingManualCreditLimits.new.up }
    end
end
