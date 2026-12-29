# Brings the stored kinds of transfers into bank accounts in line with
# Transfer#kind_for_leg after a transfer from available money into a locked or
# long-term account started counting as saving (investment_contribution), and
# again after an account's availability changes (ReconcileAccountTransferKindsJob).
# Kinds are stored per transaction, so transfers booked before that rule keep
# funds_movement until this runs; the same movement would otherwise be
# classified differently before and after the upgrade.
#
# The parent reconciler handles kind and category changes together. For bank
# accounts only confirmed transfers count, so a pending suggestion cannot
# affect budgets. The parent handles investment and crypto destinations.
class Transfer::SavingsKindReconciler < Transfer::InvestmentKindReconciler
  private
    def transfers
      scope
        .joins(inflow_transaction: { entry: :account })
        .where(status: "confirmed")
        # Every bank account, not only bound ones: after an account is marked
        # available, its earlier transfers have to lose the saving kind too.
        .where(accounts: { accountable_type: "Depository" })
        .includes(inflow_transaction: { entry: :account }, outflow_transaction: { entry: :account })
    end
end
