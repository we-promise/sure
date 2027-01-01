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

    # A leg set to a kind outside TRANSFER_KINDS (the drawer's one-time toggle)
    # stays in its transfer, but #named_accounts reads a leg's counterpart only
    # by its kind, so the account on the other side is recorded with its name
    # as on a release. Done on this write so reading a name costs nothing for
    # transactions outside a transfer.
    after_update :record_transfer_named_accounts, if: -> { saved_change_to_kind? && Transaction::TRANSFER_KINDS.include?(kind_before_last_save) && !transfer? }

    # Legs, fees and split parts of either, whose names may name an account
    # +user+ cannot open (see #name_for): those of the transfers that touch
    # such an account, and the family's transactions whose name was recorded
    # as referring to an account the user cannot open, or that no longer
    # exists and they could not open when it was deleted, whatever transfer
    # they are in now.
    scope :with_counterpart_hidden_from, ->(user) {
      accessible = Account.accessible_by(user).select(:id)
      family_accounts = user.family.accounts
      hidden_accounts = family_accounts.where.not(id: accessible)
      hidden_legs = Entry.where(account_id: hidden_accounts.select(:id), entryable_type: "Transaction").select(:entryable_id)
      transfers = Transfer.where(inflow_transaction_id: hidden_legs).or(Transfer.where(outflow_transaction_id: hidden_legs))
      recorded = Transaction
        .joins("INNER JOIN entries ON entries.entryable_type = 'Transaction' AND entries.entryable_id = transactions.id")
        .where(entries: { account_id: family_accounts.select(:id) })
        .where("transactions.extra ? 'named_account'")
        .where(RECORDED_NAME_STILL_CURRENT_SQL)
        .where.not("(transactions.extra -> 'named_account' ->> 'account_id')::uuid IN (#{accessible.to_sql})")
        .where.not("COALESCE(jsonb_exists(transactions.extra -> 'named_account' -> 'reader_ids', ?), FALSE)", user.id.to_s)
      parents = Transaction.where(transfer_id: transfers.select(:id)).or(Transaction.where(id: recorded.select(:id)))
      parent_entries = Entry.where(entryable_type: "Transaction", entryable_id: parents.select(:id))

      where(id: transfers.select(:inflow_transaction_id))
        .or(where(id: transfers.select(:outflow_transaction_id)))
        .or(where(transfer_id: transfers.select(:id)))
        .or(where(id: recorded.select(:id)))
        .or(where(id: Entry.where(parent_entry_id: parent_entries.select(:id)).select(:entryable_id)))
    }
  end

  # A recorded account (Transfer#record_named_accounts) describes the name the
  # transaction had then; it applies while the transaction keeps that name or
  # a name that still contains the account's, in any letter case
  # (Transfer::NamedAccount#named_in?). One recorded before the name was kept
  # with it applies until the next record.
  RECORDED_NAME_STILL_CURRENT_SQL = <<~SQL.squish.freeze
    (COALESCE(transactions.extra -> 'named_account' ->> 'name', entries.name) = entries.name
     OR STRPOS(LOWER(entries.name), LOWER(NULLIF(transactions.extra -> 'named_account' ->> 'account_name', ''))) > 0)
  SQL

  # What #name_for reads besides the transaction itself: the transfer it is a
  # leg of, a fee's transfer with both accounts, and the transaction a split
  # part came from. Preload it from the Transaction side when a list shows names.
  OWN_NAME_PRELOAD = {
    transfer: { inflow_transaction: { entry: :account }, outflow_transaction: { entry: :account } },
    transfer_as_inflow: { outflow_transaction: { entry: :account } },
    transfer_as_outflow: { inflow_transaction: { entry: :account } }
  }.freeze
  NAME_PRELOAD = [ OWN_NAME_PRELOAD, { entry: { parent_entry: { entryable: OWN_NAME_PRELOAD } } } ].freeze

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
  # +accessible_account_ids+ (see #redact_name).
  def name_for(accessible_account_ids)
    redact_name(entry.name, accessible_account_ids)
  end

  # +text+, this transaction's name or one made from it, as read by someone
  # who can open only the accounts in +accessible_account_ids+. A transfer leg
  # or fee is usually named after the account on the other side, and a split
  # part after what it was split from, so each account it may name that is not
  # theirs to open is replaced (Transfer::NamedAccount#redact). The text stays
  # as it is for everyone who can open them all.
  def redact_name(text, accessible_account_ids)
    named_accounts.reduce(text) { |name, account| account.redact(name, accessible_account_ids) }
  end

  # Every account this transaction's name may refer to: the one recorded with
  # the name when a transfer it was in was released or it stopped being a
  # transfer kind, the other side of the transfer it is a leg or fee of now,
  # and those of the transaction it was split from.
  def named_accounts
    # Checking those signs first keeps other transactions free of the lookups
    # below.
    return [] unless transfer? || transfer_id || recorded_named_account || entry.parent_entry_id

    parent = entry.parent_entry
    [
      Transfer::NamedAccount.load(recorded_named_account),
      Transfer::NamedAccount.of(own_counterpart_account),
      *(parent.entryable.named_accounts if parent&.transaction?)
    ].compact.uniq(&:account_id)
  end

  # The account this transaction's name refers to (#named_accounts), as a
  # series made from it keeps it: the one the name mentions, else the first.
  def named_account
    accounts = named_accounts
    accounts.find { |account| account.mentioned_in?(entry.name) } || accounts.first
  end

  # What a split part made from this transaction's name keeps in its extra,
  # so the name still reads without that account once this transaction is
  # gone (Entry#resplit!): the recorded account, with +name+ as its name.
  def named_account_record_for(name)
    recorded_named_account&.merge("name" => name)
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
    # What Transfer#record_named_accounts kept in extra, which a provider or SQL
    # may have written as something other than a hash, while it still applies
    # to the entry's name (RECORDED_NAME_STILL_CURRENT_SQL).
    def recorded_named_account
      recorded = extra["named_account"] if extra.is_a?(Hash)
      recorded if Transfer::NamedAccount.applying(recorded, entry.name)
    end

    def record_transfer_named_accounts
      transfer&.record_named_accounts
    end

    # The other side of the transfer this is a leg or fee of; nil otherwise.
    def own_counterpart_account
      if transfer_id
        # A fee belongs to its transfer through transfer_id (Transaction's own
        # #transfer is the leg's), and sits in one of its two accounts.
        fee_transfer = association(:transfer).reader
        [ fee_transfer&.from_account, fee_transfer&.to_account ].compact.find { |other| other.id != entry.account_id }
      elsif transfer?
        counterpart_account
      end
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
