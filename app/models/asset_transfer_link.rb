# A user-confirmed association only. This does not move or calculate cost basis.
class AssetTransferLink < ApplicationRecord
  belongs_to :outgoing_entry, class_name: "Entry"
  belongs_to :incoming_entry, class_name: "Entry"

  validates :outgoing_entry_id, :incoming_entry_id, uniqueness: true
  validate :compatible_movements
  validate :movements_not_already_linked
  before_validation :capture_confirmation, on: :create

  def self.writable_for_entry(entry, user:)
    writable = user.family.accounts.writable_by(user).select(:id)
    where(outgoing_entry_id: entry.id).or(where(incoming_entry_id: entry.id))
      .joins("INNER JOIN entries AS outgoing_entries ON outgoing_entries.id = asset_transfer_links.outgoing_entry_id")
      .joins("INNER JOIN entries AS incoming_entries ON incoming_entries.id = asset_transfer_links.incoming_entry_id")
      .where(outgoing_entries: { account_id: writable }, incoming_entries: { account_id: writable })
  end

  # Candidates are suggestions, never evidence sufficient to link automatically.
  def self.candidates_for(entry, user:, window: 4.days)
    accounts = user.family.accounts.writable_by(user)
    return Entry.none unless accounts.exists?(id: entry.account_id)
    return Entry.none unless movement?(entry) && entry.date
    return Entry.none if where(outgoing_entry_id: entry.id).or(where(incoming_entry_id: entry.id)).exists?

    trade = entry.entryable
    Entry.joins("INNER JOIN trades ON trades.id = entries.entryable_id AND entries.entryable_type = 'Trade'")
      .where(account_id: accounts.select(:id), excluded: false, amount: 0, date: (entry.date - window.to_i / 1.day)..(entry.date + window.to_i / 1.day))
      .where.not(account_id: entry.account_id)
      .where(trades: { security_id: trade.security_id, qty: -trade.qty, investment_activity_label: Trade::TRANSFER_LABEL })
      .where.not(id: select(:outgoing_entry_id))
      .where.not(id: select(:incoming_entry_id))
      .order(:date, :id)
  end

  def self.confirm!(outgoing_entry:, incoming_entry:, user:)
    with_locked_entries(outgoing_entry, incoming_entry) do |entries, ids|
      allowed = user.family.accounts.writable_by(user).where(id: entries.values.map(&:account_id)).count
      raise ActiveRecord::RecordNotFound unless allowed == 2
      if where(outgoing_entry_id: ids).or(where(incoming_entry_id: ids)).exists?
        raise ActiveRecord::RecordInvalid, new.tap { |link| link.errors.add(:base, "A movement is already linked") }
      end
      create!(outgoing_entry: entries.fetch(outgoing_entry.id), incoming_entry: entries.fetch(incoming_entry.id))
    end
  end

  # A backup can contain a confirmation whose legs have since changed. Such a
  # link must remain reviewable, not become a fresh confirmation on import.
  def self.restore!(outgoing_entry:, incoming_entry:, family:, stale:)
    raise ArgumentError, "stale must be a boolean" unless stale == true || stale == false

    with_locked_entries(outgoing_entry, incoming_entry) do |entries, ids|
      account_ids = entries.values.map(&:account_id)
      raise ActiveRecord::RecordNotFound unless account_ids.uniq.size == 2 && family.accounts.where(id: account_ids).count == 2

      existing = find_by(outgoing_entry_id: outgoing_entry.id, incoming_entry_id: incoming_entry.id)
      next existing if existing
      if where(outgoing_entry_id: ids).or(where(incoming_entry_id: ids)).exists?
        raise ActiveRecord::RecordInvalid, new.tap { |link| link.errors.add(:base, "A movement is already linked") }
      end

      link = new(outgoing_entry: entries.fetch(outgoing_entry.id), incoming_entry: entries.fetch(incoming_entry.id))
      if stale
        link.confirmation_snapshot = { "restored_needs_review" => true }
        link.save!(validate: false)
      else
        link.save!
      end
      link
    end
  end

  def self.with_locked_entries(outgoing_entry, incoming_entry)
    ids = [ outgoing_entry&.id, incoming_entry&.id ]
    raise ActiveRecord::RecordNotFound if ids.any?(&:nil?) || ids.uniq.size != 2

    transaction do
      ids.sort!
      # Trades are touched before their entries by ordinary trade updates.
      expected_trade_ids = Entry.where(id: ids, entryable_type: "Trade").pluck(:id, :entryable_id).to_h
      trade_ids = expected_trade_ids.values.compact.sort
      trades = Trade.where(id: trade_ids).order(:id).lock.to_a
      raise ActiveRecord::RecordNotFound unless trade_ids.uniq.size == 2 && trades.size == 2
      entries = Entry.where(id: ids).order(:id).lock.index_by(&:id)
      raise ActiveRecord::RecordNotFound unless entries.size == 2
      unless entries.values.all? { |entry| entry.entryable_type == "Trade" && expected_trade_ids[entry.id] == entry.entryable_id }
        raise ActiveRecord::RecordNotFound
      end
      yield entries, ids
    end
  end
  private_class_method :with_locked_entries

  def self.movement?(entry)
    entry && !entry.excluded? && entry.amount == 0 && entry.entryable_type == "Trade" && entry.entryable &&
      entry.entryable.investment_activity_label == Trade::TRANSFER_LABEL && entry.entryable.qty.present? && !entry.entryable.qty.zero?
  end

  # A provider or user can edit a leg after confirmation. Consumers must check
  # this before using the link; a changed movement requires renewed review.
  def needs_review?
    outgoing_entry.reload
    incoming_entry.reload
    confirmation_snapshot != snapshot
  rescue ActiveRecord::RecordNotFound
    true
  end

  private
    def capture_confirmation
      self.confirmation_snapshot = snapshot if outgoing_entry && incoming_entry
    end

    def snapshot
      { "outgoing" => movement_snapshot(outgoing_entry), "incoming" => movement_snapshot(incoming_entry) }
    end

    def movement_snapshot(entry)
      trade = entry.entryable
      { "account_id" => entry.account_id, "date" => entry.date&.iso8601,
        "excluded" => entry.excluded?, "amount" => entry.amount&.to_s("F"),
        "entryable_type" => entry.entryable_type, "entryable_id" => entry.entryable_id,
        "security_id" => trade.try(:security_id), "qty" => trade.try(:qty)&.to_s("F"),
        "label" => trade.try(:investment_activity_label), "fee" => trade.try(:fee)&.to_s("F"),
        "currency" => trade.try(:currency) }
    end

    def compatible_movements
      unless self.class.movement?(outgoing_entry) && self.class.movement?(incoming_entry)
        errors.add(:base, "Both entries must be asset transfers")
        return
      end
      out_trade = outgoing_entry.entryable
      in_trade = incoming_entry.entryable
      valid = outgoing_entry.account_id != incoming_entry.account_id &&
        outgoing_entry.account.family_id == incoming_entry.account.family_id &&
        out_trade.qty.negative? && in_trade.qty.positive? &&
        out_trade.security_id == in_trade.security_id && out_trade.qty == -in_trade.qty
      errors.add(:base, "Movements must be opposite quantities of the same asset in different accounts in the same family") unless valid
    end

    def movements_not_already_linked
      ids = [ outgoing_entry_id, incoming_entry_id ].compact
      return if ids.empty?

      links = self.class.where(outgoing_entry_id: ids).or(self.class.where(incoming_entry_id: ids))
      links = links.where.not(id: id) if persisted?
      errors.add(:base, "A movement is already linked") if links.exists?
    end
end
