# Links an entry on the investment account to its other side in another
# account as a confirmed transfer (SettlementMatching#link_transfer!), like
# Trade Republic does for settlements.
module SharesightAccount::TransferLinking
  extend ActiveSupport::Concern
  include SettlementMatching

  private

    def transfer_link_failed(leg, other, error)
      DebugLogEntry.capture(
        category: "sync",
        level: "warn",
        message: "Sharesight couldn't link #{leg.external_id} to #{other.name} as a transfer: #{error.message}",
        source: "sharesight",
        family: @sharesight_account.sharesight_item.family,
        provider_key: "sharesight"
      )
    end

    # Already part of a transfer with some account other than the portfolio's.
    def transferred_elsewhere?(entry, portfolio_account)
      transfer = entry.entryable.try(:transfer)
      return false unless transfer

      [ transfer.inflow_transaction, transfer.outflow_transaction ].none? { |transaction| transaction.entry.account_id == portfolio_account.id }
    end
end
