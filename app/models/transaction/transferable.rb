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

    # Legs, fees and fees' split parts of the transfers that touch an account
    # +user+ cannot open, whose names may name that account (see #name_for).
    scope :with_counterpart_hidden_from, ->(user) {
      hidden_accounts = user.family.accounts.where.not(id: Account.accessible_by(user).select(:id))
      hidden_legs = Entry.where(account_id: hidden_accounts.select(:id), entryable_type: "Transaction").select(:entryable_id)
      transfers = Transfer.where(inflow_transaction_id: hidden_legs).or(Transfer.where(outflow_transaction_id: hidden_legs))
      fee_entries = Entry.where(entryable_type: "Transaction", entryable_id: Transaction.where(transfer_id: transfers.select(:id)).select(:id))

      where(id: transfers.select(:inflow_transaction_id))
        .or(where(id: transfers.select(:outflow_transaction_id)))
        .or(where(transfer_id: transfers.select(:id)))
        .or(where(id: Entry.where(parent_entry_id: fee_entries.select(:id)).select(:entryable_id)))
    }
  end

  # The names Sure gives a transfer's legs and fees, which end in the other
  # account's name as it was then: "Transfer to Savings", "Payment from
  # Checking", "Transfer fee — Transfer to Savings". Case-insensitive, as a
  # bank's label for a leg the matcher paired often comes in capitals.
  GENERATED_TRANSFER_NAME = /\A((?:Transfer fee — )?(?:Transfer|Payment) (?:to|from) ).+\z/i

  # What #name_for reads besides a leg's own transfer: a fee's transfer with
  # both accounts, and the fee a split part came from. Preload it from the
  # Transaction side when a list shows names.
  FEE_TRANSFER_PRELOAD = { transfer: { inflow_transaction: { entry: :account }, outflow_transaction: { entry: :account } } }.freeze
  NAME_PRELOAD = [ FEE_TRANSFER_PRELOAD, { entry: { parent_entry: { entryable: FEE_TRANSFER_PRELOAD } } } ].freeze

  # What stands in for a hidden account inside a name. Transfer::Creator
  # writes names in English, so the stand-in is English in every locale.
  def self.hidden_account_in_name
    I18n.t("transfer.hidden_account", locale: :en)
  end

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
  # account on the other side, and a fee's split parts after the fee, so where
  # that account is not theirs to open its name is replaced, in the stored name
  # or in the shape Sure gave it. The stored name stays as it is for everyone
  # who can open both accounts.
  def name_for(accessible_account_ids)
    name = entry.name
    # Confirmed legs carry a transfer kind, fees a transfer_id and split parts
    # a parent entry; checking those first keeps other transactions free of
    # the lookups below.
    return name unless transfer? || transfer_id || entry.parent_entry_id

    hidden_account = name_counterpart_account
    return name if hidden_account.nil? || accessible_account_ids.include?(hidden_account.id)

    placeholder = Transaction::Transferable.hidden_account_in_name
    account_name = /#{Regexp.escape(hidden_account.name)}/i
    if (generated = GENERATED_TRANSFER_NAME.match(name))
      # The other account's name, as it was then, follows the generated
      # prefix, which can hold the account's current name ("Transfer", say).
      # Only what follows a name still current, such as a bank reference, stays.
      tail = /\A#{account_name}/.match(name.delete_prefix(generated[1]))&.post_match
      "#{generated[1]}#{placeholder}#{tail&.gsub(account_name, placeholder)}"
    elsif name.match?(account_name)
      name.gsub(account_name, placeholder)
    else
      name
    end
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
    # The account a leg's, fee's or fee part's name refers to. A fee belongs to
    # its transfer through transfer_id (Transaction's own #transfer is the
    # leg's), and sits in one of the transfer's two accounts, as do the parts
    # it is split into.
    def name_counterpart_account
      if (fee = transfer_id ? self : split_fee)
        fee_transfer = fee.association(:transfer).reader
        [ fee_transfer&.from_account, fee_transfer&.to_account ].compact.find { |account| account.id != entry.account_id }
      elsif transfer?
        counterpart_account
      end
    end

    # The transfer fee this transaction is a split part of, if any.
    def split_fee
      parent = entry.parent_entry
      parent.entryable if parent&.transaction? && parent.entryable.transfer_id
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
