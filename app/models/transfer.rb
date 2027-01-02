class Transfer < ApplicationRecord
  belongs_to :inflow_transaction, class_name: "Transaction", inverse_of: :transfer_as_inflow
  belongs_to :outflow_transaction, class_name: "Transaction", inverse_of: :transfer_as_outflow

  has_many :fee_transactions, class_name: "Transaction", dependent: :destroy

  attr_accessor :source_fee_amount, :destination_fee_amount, :tag_ids

  enum :status, { pending: "pending", confirmed: "confirmed" }

  validates :inflow_transaction_id, uniqueness: true
  validates :outflow_transaction_id, uniqueness: true

  validate :transfer_has_different_accounts
  validate :transfer_has_opposite_amounts
  validate :transfer_within_date_range
  validate :transfer_has_same_family

  # Runs on every destroy, including the cascade when one leg's transaction
  # (or its entry) is deleted, so the surviving leg never keeps a transfer kind
  # without a transfer.
  before_destroy :release_transactions
  # Destroying locks this row before the fee transactions and the legs, the
  # order confirm! and Entry#unsplit! take them in, so an unlink and a confirm
  # or unsplit do not deadlock each other.
  before_destroy :lock_row, prepend: true
  # A principal-only loan replays a linked payment as principal and an unlinked
  # one as a full instalment, so its balance changes when the link goes.
  after_destroy_commit :sync_principal_only_loan_legs_later

  # Raised by with_edit_lock when the transfer was deleted before its row lock
  # was taken, as when Auto Match displaces a pending guess.
  class Removed < StandardError; end

  class << self
    # How long an edit waits for any row lock before giving up.
    def edit_lock_timeout
      "5s"
    end

    # The outflow leg's kind for a transfer into this account. Transfer::Creator,
    # Family::DataImporter, auto-matching, rules and manual matches all call
    # it (the inflow leg is always funds_movement, see kind_for_leg).
    # from_account: an investment/crypto destination only counts as a
    # contribution when the source isn't itself an investment/crypto account,
    # otherwise it's a plain funds movement.
    def kind_for_account(account, from_account: nil)
      if account.loan?
        "loan_payment"
      elsif account.credit_card?
        "cc_payment"
      elsif account.investment? || account.crypto?
        if from_account && (from_account.investment? || from_account.crypto?)
          "funds_movement"
        else
          "investment_contribution"
        end
      elsif account.liability?
        "cc_payment"
      else
        "funds_movement"
      end
    end

    # The outflow kind a NEW transfer into this account starts with: the
    # destination's kind, except that a contribution starts as a plain
    # transfer when the family turned new_investment_transfers_as_spending off.
    def initial_kind_for_account(account, from_account: nil)
      kind = kind_for_account(account, from_account: from_account)
      return "funds_movement" if kind == "investment_contribution" && !account.family.new_investment_transfers_as_spending?

      kind
    end
  end

  def has_source_fee?
    derived_source_fee_amount > 0
  end

  def has_destination_fee?
    derived_destination_fee_amount > 0
  end

  def has_fees?
    has_source_fee? || has_destination_fee?
  end

  def total_fee
    derived_source_fee_amount + derived_destination_fee_amount
  end

  def derived_source_fee_amount
    fee_transactions.joins(:entry).where(entries: { account_id: from_account.id }).sum("entries.amount")
  end

  def derived_destination_fee_amount
    fee_transactions.joins(:entry).where(entries: { account_id: to_account.id }).sum("entries.amount")
  end

  def amount_abs
    inflow_transaction&.entry&.amount_money&.abs || Money.new(0, from_account&.currency || "USD")
  end

  def name
    acc = to_account
    if payment?
      acc ? "Payment to #{acc.name}" : "Payment"
    else
      acc ? "Transfer to #{acc.name}" : "Transfer"
    end
  end

  def payment?
    to_account&.liability?
  end

  def loan_payment?
    outflow_transaction&.kind == "loan_payment"
  end

  def liability_payment?
    outflow_transaction&.kind == "cc_payment"
  end

  def regular_transfer?
    outflow_transaction&.kind == "funds_movement"
  end

  def transfer_type
    return "loan_payment" if loan_payment?
    return "liability_payment" if liability_payment?
    "transfer"
  end

  # The kind a leg carries while this transfer exists: the outflow by the
  # destination account (unless the user chose whether it is an investment
  # contribution), the inflow always funds_movement.
  def kind_for_leg(transaction)
    return "funds_movement" if transaction.id == inflow_transaction_id
    return transaction.kind if investment_contribution_chosen?(transaction)

    Transfer.kind_for_account(to_account, from_account: from_account)
  end

  # A transfer into an investment or crypto account counts as an investment
  # contribution (a budgeted expense) by default. A user can make it a plain
  # transfer instead, e.g. when a brokerage or crypto account only converts
  # money into another currency.
  def investment_contribution_switchable?
    confirmed? && contribution_by_default?
  end

  def investment_contribution?
    kind_for_leg(outflow_transaction) == "investment_contribution"
  end
  alias_method :investment_contribution, :investment_contribution?

  # The user's explicit choice from update_investment_contribution!, or nil
  # while the transfer follows the default for its destination account.
  def investment_contribution_choice
    investment_contribution? if investment_contribution_chosen?(outflow_transaction)
  end

  # Switches the outflow between investment_contribution and funds_movement
  # and locks the kind, so provider syncs and Transfer::InvestmentKindReconciler
  # keep the choice. The Investment Contributions category follows the switch,
  # since a plain transfer is uncategorized (see
  # Transaction::UNCATEGORIZED_EXCLUDED_KINDS); any other category stays.
  #
  # @return [Boolean] false when this transfer cannot be switched
  def update_investment_contribution!(enabled)
    return false unless investment_contribution_switchable?

    Transfer.transaction do
      # Lock before reading the category, so a concurrent category change is
      # not overwritten by a value derived from a stale read.
      outflow_transaction.lock!

      outflow_attrs = { kind: enabled ? "investment_contribution" : "funds_movement" }
      category = outflow_transaction.category

      if enabled && category.nil?
        outflow_attrs[:category] = to_account.family.investment_contributions_category
      elsif !enabled && category && Category.all_investment_contributions_names.include?(category.name)
        outflow_attrs[:category] = nil
      end

      outflow_transaction.update!(outflow_attrs)
      outflow_transaction.lock_attr!(:kind)
    end

    true
  end

  # A family can have new transfers into investment and crypto accounts start
  # as plain transfers (Family#new_investment_transfers_as_spending). The
  # default is applied once, as if the user switched the transfer, so changing
  # the setting later, provider syncs and Transfer::InvestmentKindReconciler
  # all leave it alone. Only the paths that create or confirm a transfer call
  # this; imports restore the kinds they carry.
  def apply_new_transfer_contribution_default!
    return unless outflow_transaction.kind == "investment_contribution" && !outflow_transaction.locked?(:kind)
    return if to_account.nil? || Transfer.initial_kind_for_account(to_account, from_account: from_account) == "investment_contribution"

    update_investment_contribution!(false)
  end

  # The outflow kind confirm! leaves on this transfer once newly confirmed: the
  # contribution choice locked on the outflow, otherwise the family's default
  # for the destination (any other locked kind is replaced). Match previews
  # report it; the Investment Contributions category follows the kind.
  def initial_outflow_kind
    return outflow_transaction.kind if investment_contribution_chosen?(outflow_transaction)

    Transfer.initial_kind_for_account(to_account, from_account: from_account)
  end

  # Based on the destination account rather than outflow_transaction.kind,
  # which can be stale on rows a provider sync overwrote before
  # Account::ProviderImportAdapter derived matched legs from their transfer
  # (see Transaction#payment?, which has the same to_account-based reasoning).
  def categorizable?
    return false unless to_account

    !Transaction::UNCATEGORIZED_EXCLUDED_KINDS.include?(kind_for_leg(outflow_transaction))
  end

  # Runs the block in a transaction holding this transfer's row lock, taken and
  # reloaded before the block runs. Auto Match locks a pending guess the same
  # way before displacing it, so an edit can't write a fee or leg against a
  # transfer that is being deleted. Every lock wait in the transaction is
  # bounded by edit_lock_timeout, and raises ActiveRecord::LockWaitTimeout
  # past it, so a long Auto Match run can't hold the request. The timeout is
  # SET LOCAL, so it lasts until the outermost transaction ends; call this
  # outside any open transaction.
  def with_edit_lock
    Transfer.transaction do
      Transfer.connection.select_value(
        Transfer.sanitize_sql_array([ "SELECT set_config('lock_timeout', ?, true)", Transfer.edit_lock_timeout ])
      )
      begin
        lock!
      rescue ActiveRecord::RecordNotFound
        raise Removed
      end
      yield
    end
  end

  def reject!
    Transfer.transaction do
      RejectedTransfer.find_or_create_by!(inflow_transaction_id: inflow_transaction_id, outflow_transaction_id: outflow_transaction_id)
      destroy!
    end
  end

  # Auto-matched transfers start out pending and leave both transactions as
  # they were, so an unconfirmed suggestion never moves budgets or reports.
  # The transfer kinds (and the Investment Contributions category) only apply
  # once the user confirms the match.
  def confirm!
    # A pending pair saved as confirmed by this instance just before this call
    # is still new; the persisted status can no longer show it.
    saved_as_confirmed = previously_new_record? || saved_change_to_status?(to: "confirmed")

    Transfer.transaction do
      # Raises RecordNotFound when the transfer was removed in the meantime,
      # for example with an unsplit part, instead of giving its surviving leg a
      # transfer kind.
      persisted_status = Transfer.lock.find(id).status
      # Read under the lock: a re-confirm of a transfer another instance (or a
      # provider linker replaying its pairs) already confirmed must not apply
      # the family default again.
      newly_confirmed = persisted_status == "pending" || saved_as_confirmed

      update!(status: "confirmed")
      # Reload under lock: a kind lock or other locked attribute committed since
      # the outflow was loaded must survive the locked_attributes written below.
      outflow_transaction.lock!

      # The kind is determined by the DESTINATION account (inflow), matching
      # Transfer::Creator logic, unless the user (or the family default) already
      # chose whether it is an investment contribution.
      chosen = investment_contribution_chosen?(outflow_transaction)
      outflow_kind = chosen ? outflow_transaction.kind : Transfer.kind_for_account(to_account, from_account: from_account)
      outflow_attrs = { kind: outflow_kind }

      # Any other locked kind (e.g. one_time) is replaced, and its lock goes
      # with it: a kind lock on a contribution leg means the user's choice, and
      # the family default below must still apply, as initial_outflow_kind
      # reports.
      if !chosen && contribution_by_default? && outflow_transaction.locked?(:kind)
        outflow_attrs[:locked_attributes] = outflow_transaction.locked_attributes.except("kind")
      end

      if outflow_kind == "investment_contribution" && outflow_transaction.category_id.blank?
        category = to_account.family.investment_contributions_category
        outflow_attrs[:category] = category if category.present?
      end

      inflow_transaction.update!(kind: "funds_movement")
      outflow_transaction.update!(outflow_attrs)
      apply_new_transfer_contribution_default! if newly_confirmed
    end

    # The legs just stopped being ordinary transactions, so a bill suggestion
    # detected from them can now be retired. A family that never syncs would
    # otherwise keep it until someone reruns detection by hand. Scheduling
    # waits for every enclosing transaction: the debounce timestamp lives in
    # the cache, and a rolled-back confirmation must not supersede a queued run.
    family = to_account.family
    ActiveRecord.after_all_transactions_commit { RecurringTransaction.identify_patterns_for(family) }
  end

  def date
    inflow_transaction&.entry&.date
  end

  def sync_account_later
    inflow_transaction&.entry&.sync_account_later
    outflow_transaction&.entry&.sync_account_later
    fee_transactions.each { |t| t.entry&.sync_account_later }
  end

  def principal_only_loan_transfer?
    [ from_account, to_account ].compact.any? { |account| principal_only_loan?(account) }
  end

  def to_account
    inflow_transaction&.entry&.account
  end

  def from_account
    outflow_transaction&.entry&.account
  end

  private
    # Reads the status under the lock. When a confirm committed after the
    # caller loaded this transfer, the legs it loaded are stale too, so they are
    # read again: release_transactions resets the kinds the confirm set.
    def lock_row
      current_status = Transfer.where(id: id).lock.pick(:status)
      return if current_status.nil? || current_status == status

      self.status = current_status
      inflow_transaction&.reload
      outflow_transaction&.reload
    end

    def contribution_by_default?
      to_account.present? && Transfer.kind_for_account(to_account, from_account: from_account) == "investment_contribution"
    end

    # The outflow kind update_investment_contribution! set and locked.
    def investment_contribution_chosen?(transaction)
      transaction.locked?(:kind) &&
        %w[investment_contribution funds_movement].include?(transaction.kind) &&
        contribution_by_default?
    end

    # Gives each surviving transaction back its standalone state. When the
    # transfer goes because one leg is being deleted (dependent: :destroy on
    # Transaction), that leg is skipped.
    def release_transactions
      deleted_leg_key = destroyed_by_association&.foreign_key&.to_s

      { "inflow_transaction_id" => inflow_transaction, "outflow_transaction_id" => outflow_transaction }.each do |key, transaction|
        next if transaction.nil? || key == deleted_leg_key
        next unless Transaction.exists?(transaction.id)
        begin
          # A pending auto-match never changed the kind (see #confirm!), so a
          # transfer kind on its transactions predates the match and stays.
          if transaction.transfer? && !pending?
            transaction.update!(kind: "standard")
            # A kind locked by update_investment_contribution! belonged to this transfer.
            transaction.unlock_attr!(:kind) if transaction.locked?(:kind)
          end
          # The entry survives this destroy (only the Transfer join row and
          # fee transactions go away), but a key Transfer::Creator gave it must
          # not: a later retry of the original create request looks up that
          # key, finds no Transfer anymore, and would otherwise hit the unique
          # index on the stale entry and raise instead of creating a new
          # transfer (see Transfer::Creator#find_existing_transfer). Creator
          # only makes confirmed transfers, so a pending one's key came from
          # the transaction itself (the standalone form) and stays, letting
          # that form's retry still find its entry.
          transaction.entry.update!(idempotency_key: nil) if !pending? && transaction.entry&.idempotency_key.present?
        rescue ActiveRecord::RecordNotFound
        rescue NoMethodError
          next
        end
      end
    end

    def principal_only_loan?(account)
      account.loan? && account.loan.amortizable? && account.loan.principal_only_transfers?
    end

    # Only the loan's balance depends on the link. Skips a leg whose entry went
    # with this transfer.
    def sync_principal_only_loan_legs_later
      [ inflow_transaction, outflow_transaction ].each do |transaction|
        entry = transaction&.entry
        next unless entry && Entry.exists?(entry.id) && principal_only_loan?(entry.account)

        entry.sync_account_later
      end
    end

    def transfer_has_different_accounts
      return unless inflow_transaction&.entry && outflow_transaction&.entry
      errors.add(:base, :different_accounts) if to_account == from_account
    end

    def transfer_has_same_family
      return unless inflow_transaction&.entry && outflow_transaction&.entry
      errors.add(:base, :same_family) unless to_account&.family == from_account&.family
    end

    def transfer_has_opposite_amounts
      return unless inflow_transaction&.entry && outflow_transaction&.entry

      inflow_entry = inflow_transaction.entry
      outflow_entry = outflow_transaction.entry

      inflow_amount_raw = inflow_entry.amount
      outflow_amount_raw = outflow_entry.amount

      errors.add(:base, :opposite_amounts) unless inflow_amount_raw.negative? && outflow_amount_raw.positive?

      if inflow_entry.currency == outflow_entry.currency
        errors.add(:base, :opposite_amounts) if inflow_amount_raw + outflow_amount_raw != 0
      end
    end

    def transfer_within_date_range
      return unless inflow_transaction&.entry && outflow_transaction&.entry

      date_diff = (inflow_transaction.entry.date - outflow_transaction.entry.date).abs
      max_days = status == "confirmed" ? 30 : 4
      errors.add(:base, :within_days, count: max_days) if date_diff > max_days
    end
end
