# Binance spot/futures trades and Coinbase buys and sells were written with
# their cash flow inverted: a buy as money arriving, a sell as money leaving.
# The processors are fixed, but both skip an entry whose external_id they
# already have, so a resync never revisits the rows they wrote before.
#
# The trade's quantity already carried the right sign, so it decides: a Buy or
# Sell entry whose amount disagrees with its trade's quantity is flipped. Other
# Coinbase activity (staking rewards, transfers) shares the coinbase_txn_
# prefix but is signed on purpose. A user can clear a label, so a row without
# one is taken there only when its name says it is a buy or sell; the processor
# corrects any other as it labels it. A row that already agrees is left alone,
# which makes the migration safe to run more than once, and an entry the user
# edited is left for them.
#
# The balance series was derived from the inverted flows, so each corrected
# account gets a sync of its own. The next provider sync is not enough: it
# stops before the balances when the connection is broken.
class FixBinanceAndCoinbaseTradeEntrySigns < ActiveRecord::Migration[8.1]
  # The update commits before any sync is queued, so a worker reads the
  # corrected rows, and a queue that is down cannot undo them.
  disable_ddl_transaction!

  def up
    flipped = execute(<<~'SQL').to_a
      UPDATE entries
      SET amount = -amount
      WHERE entryable_type = 'Trade'
        AND user_modified = false
        AND amount <> 0
        AND (
          (source = 'binance' AND (external_id LIKE 'binance\_spot\_%' OR external_id LIKE 'binance\_futures\_%'))
          OR (source = 'coinbase' AND (external_id LIKE 'coinbase\_txn\_%' OR external_id LIKE 'coinbase\_buy\_%' OR external_id LIKE 'coinbase\_sell\_%'))
        )
        AND EXISTS (
          SELECT 1 FROM trades
          WHERE trades.id = entries.entryable_id
            AND (
              trades.investment_activity_label IN ('Buy', 'Sell')
              OR (COALESCE(trades.investment_activity_label, '') = ''
                AND (external_id NOT LIKE 'coinbase\_txn\_%' OR name LIKE 'Buy %' OR name LIKE 'Sell %'))
            )
            AND trades.qty <> 0
            AND SIGN(trades.qty) <> SIGN(entries.amount)
        )
      RETURNING account_id
    SQL

    return say "No inverted Binance or Coinbase trade entries found" if flipped.empty?

    account_ids = flipped.map { |row| row["account_id"] }.uniq
    say "Flipped #{flipped.size} Binance and Coinbase trade entries across #{account_ids.size} accounts"
    account_ids.each { |account_id| rebuild_balances(account_id) }
  end

  # The rows that were flipped cannot be told apart afterwards from rows that
  # were right to begin with, so there is nothing to put back.
  def down
    raise ActiveRecord::IrreversibleMigration
  end

  private
    # A sync that is already running may have read the inverted rows, so it is
    # asked to run again when it finishes. It is asked before sync_later, which
    # would join it; one that has just finished refuses, and a new sync is queued.
    def rebuild_balances(account_id)
      account = Account.find(account_id)
      running = account.syncs.visible.where(status: "syncing").first
      account.sync_later unless running&.request_full_resync_while_running
    rescue => e
      say "Could not schedule a sync for account #{account_id} (#{e.message}); its balances are rebuilt on its next sync"
    end
end
