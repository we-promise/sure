# frozen_string_literal: true

# Links the two legs of a move between one bunq connection's own monetary accounts as a
# confirmed Transfer.
#
# bunq books such a move as an ordinary payment on each account and names the
# counterparty after the account holder, so nothing in the text says "transfer". The
# counterparty IBAN does: when it belongs to another linked account of the same
# connection, the pair is known rather than guessed, so it is confirmed straight away —
# the same reasoning as WiseItem::InterbalanceLinker for Wise's own balances.
#
# Both legs must be imported before a pair can be linked, and the second account is not
# guaranteed to be synced in the same run, so this runs on every sync and links whatever
# has become linkable since the last one. A pair a person removed is recorded in
# RejectedTransfer and stays unlinked.
class BunqItem::SelfTransferLinker
  # The converse of the sync window: this many pairs can be too old to pair and fail on
  # every run, so the reasons go into one log line per sync instead of one per pair.
  MAX_LOGGED_PROBLEMS = 20

  class << self
    # Whether the linker would link this transfer's legs again on the next sync: one of
    # the links it makes between two accounts of a single connection. Removing such a
    # link has to reject the pair (TransfersController#destroy) rather than destroy it,
    # otherwise the next sync recreates exactly what the person removed.
    def relinks?(transfer)
      entries = legs(transfer)
      return false unless entries.all? { |entry| entry&.source == "bunq" }

      item_ids = BunqAccount
        .joins(:account_provider)
        .where(account_providers: { account_id: entries.map(&:account_id) })
        .distinct
        .pluck(:bunq_item_id)
      return false unless item_ids.one?

      account_numbers = BunqAccount
        .joins(:account_provider)
        .where(bunq_item_id: item_ids.first)
        .pluck("account_providers.account_id", :account_number)
        .to_h

      system_link?(transfer, account_numbers)
    end

    # Whether this transfer is one the linker made: both legs are bunq payments of the
    # same connection, each naming the other's account as its counterparty, with nothing
    # a person added to it.
    # The two legs of one move between this connection's own accounts: each one's
    # counterparty IBAN is the other's account number. Notes or a fee on the
    # transfer do not change that — the next sync pairs the same legs again, so a
    # removal has to reject the pair instead of deleting and recreating it.
    def system_link?(transfer, account_numbers_by_account_id)
      outflow, inflow = legs(transfer)
      return false unless outflow && inflow && outflow.account_id != inflow.account_id

      outflow_iban = account_numbers_by_account_id[outflow.account_id]
      inflow_iban = account_numbers_by_account_id[inflow.account_id]
      return false if outflow_iban.blank? || inflow_iban.blank?

      iban_of(outflow) == inflow_iban && iban_of(inflow) == outflow_iban
    end

    # The counterparty IBAN bunq reported for the entry, when it carried one.
    def iban_of(entry)
      entry.transaction&.extra&.dig("bunq", "counterparty_iban").presence
    end

    private

      def legs(transfer)
        [ transfer.outflow_transaction&.entry, transfer.inflow_transaction&.entry ]
      end
  end

  attr_reader :bunq_item, :stats

  def initialize(bunq_item, stats: {})
    @bunq_item = bunq_item
    @stats = stats
  end

  # @return [Integer] the number of pairs linked in this run
  def link!
    linked = 0
    problems = []

    linked_accounts.each do |bunq_account|
      each_unlinked_self_transfer(bunq_account) do |entry|
        counterpart = counterpart_entry(entry, bunq_account)
        next if counterpart.nil?

        begin
          proposal = shared_pending_transfer(entry.transaction, counterpart.transaction)
          if proposal
            # The family's own matcher proposed this pair as a pending transfer while
            # the legs were being imported, before this linker ran. bunq proves the
            # pairing with the counterparty IBAN, so that proposal is the same
            # decision — confirming it is what stops the family confirming every move
            # between its own accounts by hand.
            proposal.confirm!
          else
            Transfer::Matcher.new(entry.transaction).match_with!(counterpart.transaction)
          end
          linked += 1
        rescue Transfer::Matcher::Error, ActiveRecord::RecordInvalid => e
          # Another pair claimed one of the two transactions first, or the amounts moved.
          # Neither is worth failing a sync over; the next sync retries.
          problems << "#{entry.id}: #{e.message}"
        end
      end
    end

    record(linked, problems)
    linked
  end

  private
    def linked_accounts
      @linked_accounts ||= bunq_item.bunq_accounts.includes(:account_provider).select(&:account_provider).select do |bunq_account|
        bunq_account.account.present?
      end
    end

    # The IBAN a payment's counterparty is reachable at, when that IBAN is one of this
    # connection's own accounts. Anything else is an ordinary payee.
    # A bunq account without an IBAN cannot identify a counterparty, and keying it
    # under nil would let two of them pair unrelated payments that happen to mirror
    # each other on the same day.
    def account_by_iban
      @account_by_iban ||= linked_accounts
        .select { |bunq_account| bunq_account.account_number.present? }
        .index_by(&:account_number)
    end

    def each_unlinked_self_transfer(bunq_account)
      bunq_account.account.entries
        .where(source: "bunq", entryable_type: "Transaction", excluded: false)
        .includes(:entryable)
        .find_each do |entry|
          peer = account_by_iban[counterparty_iban(entry)]
          next if peer.nil? || peer.account.id == entry.account_id
          next if entry.transaction.nil?

          # A confirmed pair is done; a pending one is a proposal this linker may
          # confirm, which link! decides once it has found the counterpart.
          existing = entry.transaction.transfer
          next if existing.present? && !existing.pending?

          yield entry
        end
    end

    # The mirrored leg in the peer account: same day, opposite amount, same currency, and
    # its own counterparty IBAN pointing back at this account. Same day is what bunq's
    # own booking does, and a wider window would only add ways to pair a coincidence.
    def counterpart_entry(entry, bunq_account)
      peer = account_by_iban[counterparty_iban(entry)]
      return nil if peer.nil?

      peer.account.entries
        .where(
          source: "bunq",
          entryable_type: "Transaction",
          excluded: false,
          date: entry.date,
          amount: -entry.amount,
          currency: entry.currency
        )
        .includes(:entryable)
        .find do |candidate|
          next false if candidate.id == entry.id

          transaction = candidate.transaction
          next false if transaction.nil?

          # The counterpart may already belong to the pending proposal these two legs
          # share; anything else carrying a transfer is not this linker's to touch.
          existing = transaction.transfer
          next false if existing.present? && !(existing.pending? && existing == entry.transaction.transfer)

          next false unless counterparty_iban(candidate) == bunq_account.account_number

          !rejected_pair?(entry.transaction, transaction)
        end
    end

    # The pending proposal that already joins exactly these two legs, if there is one.
    def shared_pending_transfer(one, other)
      transfer = one.transfer || other.transfer
      return nil if transfer.nil? || !transfer.pending?
      return nil unless [ transfer.inflow_transaction_id, transfer.outflow_transaction_id ].sort == [ one.id, other.id ].sort

      transfer
    end

    def counterparty_iban(entry)
      self.class.iban_of(entry)
    end

    def rejected_pair?(outflow, inflow)
      RejectedTransfer.exists?(inflow_transaction_id: inflow.id, outflow_transaction_id: outflow.id) ||
        RejectedTransfer.exists?(inflow_transaction_id: outflow.id, outflow_transaction_id: inflow.id)
    end

    def record(linked, problems)
      stats["transfers_linked"] = linked if linked.positive?
      return if problems.empty?

      stats["transfers_unlinked"] = problems.size
      Rails.logger.info(
        "BunqItem::SelfTransferLinker - #{problems.size} own-account " \
        "pair(s) left unlinked: #{problems.first(MAX_LOGGED_PROBLEMS).join('; ')}"
      )
    end
end
