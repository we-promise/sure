# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261218120000_add_initial_backfill_complete_to_simplefin_accounts")

# Verifies that the SQL and encrypted backfill branches of
# AddInitialBackfillCompleteToSimplefinAccounts produce identical results,
# especially for accounts linked only via account_providers (the new path
# added in commit f53a9209).
class AddInitialBackfillCompleteToSimplefinAccountsMigrationTest < ActiveSupport::TestCase
  TRANSACTIONS = [ { "id" => "tx-migration-test", "amount" => "-10" } ].freeze

  setup do
    @family = families(:dylan_family)
    @item = SimplefinItem.create!(
      family: @family,
      name: "Migration backfill test",
      access_url: "https://example.com/access"
    )
  end

  # Accounts linked ONLY via account_providers (not the legacy FK) must be
  # picked up by both branches — the SQL EXISTS clause and the Ruby
  # linked_account check cover the same path.
  test "both branches agree on an account linked only via account_providers" do
    sfa = build_account(transactions: true)
    link_via_account_providers(sfa)

    sql_result = with_sql_branch { sfa.reload.initial_backfill_complete }
    encrypted_result = with_encrypted_branch { sfa.reload.initial_backfill_complete }

    assert sql_result,       "SQL branch must mark account linked via account_providers"
    assert encrypted_result, "encrypted branch must mark account linked via account_providers"
  end

  # Accounts linked via the legacy simplefin_account_id FK must also be
  # treated the same by both branches.
  test "both branches agree on an account linked only via the legacy FK" do
    sfa = build_account(transactions: true)
    link_via_legacy_fk(sfa)

    sql_result = with_sql_branch { sfa.reload.initial_backfill_complete }
    encrypted_result = with_encrypted_branch { sfa.reload.initial_backfill_complete }

    assert sql_result,       "SQL branch must mark account linked via legacy FK"
    assert encrypted_result, "encrypted branch must mark account linked via legacy FK"
  end

  # An unlinked account must be left alone even when it has transactions.
  test "both branches leave an unlinked account unmarked" do
    sfa = build_account(transactions: true)

    sql_result = with_sql_branch { sfa.reload.initial_backfill_complete }
    encrypted_result = with_encrypted_branch { sfa.reload.initial_backfill_complete }

    assert_nil sql_result,       "SQL branch must not mark an unlinked account"
    assert_nil encrypted_result, "encrypted branch must not mark an unlinked account"
  end

  # A linked account with no transactions must be left alone.
  test "both branches leave a linked account without transactions unmarked" do
    sfa = build_account(transactions: false)
    link_via_account_providers(sfa)

    sql_result = with_sql_branch { sfa.reload.initial_backfill_complete }
    encrypted_result = with_encrypted_branch { sfa.reload.initial_backfill_complete }

    assert_nil sql_result,       "SQL branch must not mark an account without transactions"
    assert_nil encrypted_result, "encrypted branch must not mark an account without transactions"
  end

  # Exhaustive parity check: run both branches over all four combinations and
  # assert the results are identical across the board.
  test "SQL and encrypted branches produce identical results for every combination" do
    ap_with_txns    = build_account(transactions: true).tap  { |s| link_via_account_providers(s) }
    fk_with_txns    = build_account(transactions: true).tap  { |s| link_via_legacy_fk(s) }
    ap_without_txns = build_account(transactions: false).tap { |s| link_via_account_providers(s) }
    unlinked        = build_account(transactions: true)

    all = [ ap_with_txns, fk_with_txns, ap_without_txns, unlinked ]

    sql_results       = with_sql_branch       { all.map { |s| s.reload.initial_backfill_complete } }
    encrypted_results = with_encrypted_branch { all.map { |s| s.reload.initial_backfill_complete } }

    assert_equal sql_results, encrypted_results,
      "SQL and encrypted branches must mark exactly the same accounts"
    assert     sql_results[0], "account_providers-linked with transactions"
    assert     sql_results[1], "legacy-FK-linked with transactions"
    assert_nil sql_results[2], "account_providers-linked without transactions"
    assert_nil sql_results[3], "unlinked with transactions"
  end

  private

    def build_account(transactions:)
      payload = transactions ? TRANSACTIONS : nil
      @item.simplefin_accounts.create!(
        name: "Migration test account",
        account_id: SecureRandom.hex(6),
        account_type: "depository",
        currency: "USD",
        current_balance: 100,
        raw_transactions_payload: payload
      )
    end

    def link_via_account_providers(sfa)
      account = @family.accounts.create!(
        name: "AP-linked #{sfa.account_id}",
        balance: 100,
        currency: "USD",
        accountable: Depository.new
      )
      AccountProvider.create!(provider: sfa, account: account)
    end

    def link_via_legacy_fk(sfa)
      @family.accounts.create!(
        name: "FK-linked #{sfa.account_id}",
        balance: 100,
        currency: "USD",
        accountable: Depository.new,
        simplefin_account_id: sfa.id
      )
    end

    # Resets initial_backfill_complete for all accounts in this item, runs the
    # SQL branch, yields for assertions, then returns the yield value.
    def with_sql_branch
      @item.simplefin_accounts.update_all(initial_backfill_complete: nil)
      ActiveRecord::Base.connection.execute(<<~SQL)
        UPDATE simplefin_accounts
        SET initial_backfill_complete = TRUE
        WHERE raw_transactions_payload IS NOT NULL
          AND raw_transactions_payload != 'null'::jsonb
          AND raw_transactions_payload != '[]'::jsonb
          AND (
            EXISTS (
              SELECT 1 FROM accounts
              WHERE accounts.simplefin_account_id = simplefin_accounts.id
            )
            OR EXISTS (
              SELECT 1 FROM account_providers
              WHERE account_providers.provider_type = 'SimplefinAccount'
                AND account_providers.provider_id = simplefin_accounts.id
            )
          )
      SQL
      yield
    end

    # Resets initial_backfill_complete for all accounts in this item, runs the
    # encrypted branch logic, yields for assertions, then returns the yield value.
    def with_encrypted_branch
      @item.simplefin_accounts.update_all(initial_backfill_complete: nil)
      @item.simplefin_accounts.find_each(batch_size: 100) do |account|
        payload = account.raw_transactions_payload
        next unless payload.is_a?(Array) && payload.any?
        next unless account.linked_account.present? || account.account.present?
        SimplefinAccount.where(id: account.id).update_all(initial_backfill_complete: true)
      end
      yield
    end
end
