module Transaction::Transferable
  extend ActiveSupport::Concern

  included do
    # inverse_of is load-bearing, not cosmetic: Transfer#categorizable? calls
    # from_account on every transfer row of the transactions index, which walks
    # transfer.outflow_transaction.entry.account. The index only preloads the
    # counterparty (inflow) leg, so without the inverse each outflow row
    # re-queries its own transaction, entry and account (an N+1 that
    # TransactionsControllerTest "index preloads transfer counterparty entry
    # and account to avoid N+1" catches).
    has_one :transfer_as_inflow, class_name: "Transfer", foreign_key: "inflow_transaction_id", inverse_of: :inflow_transaction, dependent: :destroy
    has_one :transfer_as_outflow, class_name: "Transfer", foreign_key: "outflow_transaction_id", inverse_of: :outflow_transaction, dependent: :destroy

    # We keep track of rejected transfers to avoid auto-matching them again
    has_one :rejected_transfer_as_inflow, class_name: "RejectedTransfer", foreign_key: "inflow_transaction_id", dependent: :destroy
    has_one :rejected_transfer_as_outflow, class_name: "RejectedTransfer", foreign_key: "outflow_transaction_id", dependent: :destroy

    # Legs, fees and split parts of either, whose names may name an account
    # +user+ cannot open (see #name_for): those of the transfers that touch
    # such an account, and the legs released from one, whose recorded
    # account the user cannot open or no longer exists.
    scope :with_counterpart_hidden_from, ->(user) {
      accessible = Account.accessible_by(user).select(:id)
      hidden_accounts = user.family.accounts.where.not(id: accessible)
      hidden_legs = Entry.where(account_id: hidden_accounts.select(:id), entryable_type: "Transaction").select(:entryable_id)
      transfers = Transfer.where(inflow_transaction_id: hidden_legs).or(Transfer.where(outflow_transaction_id: hidden_legs))
      released = Transaction.where.not(kind: Transaction::TRANSFER_KINDS).where(transfer_id: nil)
        .where("transactions.extra ? 'named_account'")
        .where.not("(transactions.extra -> 'named_account' ->> 'account_id')::uuid IN (#{accessible.to_sql})")
      parents = Transaction.where(transfer_id: transfers.select(:id)).or(released)
      parent_entries = Entry.where(entryable_type: "Transaction", entryable_id: parents.select(:id))

      where(id: transfers.select(:inflow_transaction_id))
        .or(where(id: transfers.select(:outflow_transaction_id)))
        .or(where(transfer_id: transfers.select(:id)))
        .or(where(id: released.select(:id)))
        .or(where(id: Entry.where(parent_entry_id: parent_entries.select(:id)).select(:entryable_id)))
    }
  end

  # What #name_for reads besides a leg's own transfer: a fee's transfer with
  # both accounts, and the transaction a split part came from. Preload it from
  # the Transaction side when a list shows names.
  FEE_TRANSFER_PRELOAD = { transfer: { inflow_transaction: { entry: :account }, outflow_transaction: { entry: :account } } }.freeze
  NAME_PRELOAD = [ FEE_TRANSFER_PRELOAD, { entry: { parent_entry: { entryable: FEE_TRANSFER_PRELOAD } } } ].freeze

  def transfer
    transfer_as_inflow || transfer_as_outflow
  end

  # The account on the other side of this transfer leg; nil for any other
  # transaction.
  def counterpart_account
    if transfer_as_outflow
      transfer_as_outflow.to_account
    elsif transfer_as_inflow
      transfer_as_inflow.from_account
    end
  end

  # The entry's name as read by someone who can open only the accounts in
  # +accessible_account_ids+. A transfer leg or fee is usually named after the
  # account on the other side, and a split part after what it was split from,
  # so where that account is not theirs to open its name is replaced (see
  # Transfer::NamedAccount#redact). The stored name stays as it is for everyone
  # who can open both accounts.
  def name_for(accessible_account_ids)
    name = entry.name
    # Confirmed legs carry a transfer kind, fees a transfer_id, released legs
    # a recorded account and split parts a parent entry; checking those first
    # keeps other transactions free of the lookups below.
    return name unless transfer? || transfer_id || recorded_named_account || entry.parent_entry_id

    named_account&.redact(name, accessible_account_ids) || name
  end

  # The account this transaction's name may refer to: the other side of the
  # transfer it is a leg or fee of, the one recorded when its transfer was
  # released, or else that of the transaction it was split from.
  def named_account
    account =
      if transfer_id
        # A fee belongs to its transfer through transfer_id (Transaction's own
        # #transfer is the leg's), and sits in one of its two accounts.
        fee_transfer = association(:transfer).reader
        [ fee_transfer&.from_account, fee_transfer&.to_account ].compact.find { |other| other.id != entry.account_id }
      elsif transfer?
        counterpart_account
      end

    Transfer::NamedAccount.of(account) ||
      Transfer::NamedAccount.load(recorded_named_account) ||
      entry.parent_entry&.then { |parent| parent.entryable.named_account if parent.transaction? }
  end

  # Keeps the account on the other side of +transfer+, which is being
  # released, so the name still reads without it (see #named_account).
  def record_named_account(transfer)
    named = Transfer::NamedAccount.of(transfer.inflow_transaction_id == id ? transfer.from_account : transfer.to_account)
    self.extra = (extra || {}).merge("named_account" => named.to_h) if named && (extra.nil? || extra.is_a?(Hash))
  end

  def transfer_match_candidates(
    date_window: 30,
    exchange_rate_tolerance: Family::AutoTransferMatchable.manual_match_exchange_rate_tolerance
  )
    candidates_scope = if self.entry.amount.negative?
      family_matches_scope(date_window: date_window, exchange_rate_tolerance: exchange_rate_tolerance, inflow_transaction_id: self.id)
    else
      family_matches_scope(date_window: date_window, exchange_rate_tolerance: exchange_rate_tolerance, outflow_transaction_id: self.id)
    end

    candidates = candidates_scope.map do |match|
      Transfer.new(
        inflow_transaction_id: match.inflow_transaction_id,
        outflow_transaction_id: match.outflow_transaction_id,
      )
    end

    likeliest_first(candidates)
  end

  private
    # What #record_named_account kept in extra, which a provider or SQL may
    # have written as something other than a hash.
    def recorded_named_account
      extra["named_account"] if extra.is_a?(Hash)
    end

    # A pair the user already rejected goes last, and a counterpart in this
    # transaction's category goes first (and is preselected in the dialog), so
    # the dialog a list hint opens defaults to the kind of pair the hint found;
    # otherwise the query's order (exact amounts, then nearest date) stays.
    def likeliest_first(candidates)
      counterpart_id = ->(candidate) { candidate.inflow_transaction_id == id ? candidate.outflow_transaction_id : candidate.inflow_transaction_id }
      category_ids = Transaction.where(id: candidates.map(&counterpart_id)).pluck(:id, :category_id).to_h
      rejected_counterpart_ids = RejectedTransfer.where(inflow_transaction_id: id).pluck(:outflow_transaction_id) +
        RejectedTransfer.where(outflow_transaction_id: id).pluck(:inflow_transaction_id)

      candidates.each_with_index
                .sort_by do |candidate, index|
                  counterpart = counterpart_id.call(candidate)
                  [
                    rejected_counterpart_ids.include?(counterpart) ? 1 : 0,
                    category_ids[counterpart] == category_id ? 0 : 1,
                    index
                  ]
                end
                .map(&:first)
    end

    def family_matches_scope(date_window:, **filters)
      self.entry.account.family.transfer_match_candidates(date_window: date_window, **filters)
    end
end
