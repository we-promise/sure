# Records units of one asset moving between two crypto accounts the user keeps
# by hand: a trade out of one and a trade into the other, both labelled Transfer
# and with a zero amount, so no cash moves and neither side counts as a sale or
# a buy.
class Crypto::TransferForm
  include ActiveModel::Model
  include ActiveModel::Attributes

  attribute :to_account_id, :string
  attribute :security_id, :string
  attribute :date, :date, default: -> { Date.current }
  attribute :sent_qty, :decimal
  # What arrived. Blank means all of it; less than sent_qty when the network
  # fee was taken from the units sent.
  attribute :received_qty, :decimal

  # to_accounts are the accounts the user may write to, so the form can only
  # name one of those.
  attr_accessor :from_account, :to_accounts

  validates :date, presence: true
  validates :sent_qty, numericality: { greater_than: 0 }
  validates :received_qty, numericality: { greater_than: 0, less_than_or_equal_to: :sent_qty }, allow_nil: true, if: -> { sent_qty&.positive? }
  validates :to_account, :security, presence: true
  validate :units_are_held, if: -> { security && date && sent_qty&.positive? }

  # Linked accounts are left out: their provider reports the movement itself.
  def self.eligible(accounts)
    accounts.listable_manual.where(accountable_type: "Crypto")
  end

  def destinations
    @destinations ||= self.class.eligible(to_accounts).visible.where.not(id: from_account.id).alphabetically
  end

  # Security => units the source account holds today, for the assets it still
  # holds. The others have no units left to send, on any date.
  def assets
    @assets ||= begin
      units = units_by_security_id(on: Date.current).select { |_, qty| qty.positive? }
      Security.standard.where(id: units.keys).order(:ticker).index_with { |security| units[security.id] }
    end
  end

  def to_account
    destinations.find { |account| account.id == to_account_id }
  end

  def security
    @security ||= Security.standard.where(id: from_account.trades.select(:security_id)).find_by(id: security_id)
  end

  def save
    Account.transaction do
      # Deleting either account would take only its side of the transfer with
      # it, so both are held, and looked up again in case that was requested
      # since they were loaded.
      Account.where(id: [ from_account.id, to_account&.id ]).order(:id).lock.load
      from_account.reload
      destinations.reset
      raise ActiveRecord::RecordNotFound if from_account.pending_deletion?
      next false unless valid?

      price = unit_price
      entries = [
        create_entry(from_account, :sent, -sent_qty, price),
        create_entry(to_account, :received, received_qty || sent_qty, price)
      ]
      # Queued once this commits. Asked for in here, so that a failure to queue
      # is reported instead of raised after the transfer was saved.
      entries.each(&:sync_account_later)
      true
    end
  end

  private
    # On the transfer date and on every later day the position changes, so that
    # a transfer dated in the past cannot take units that have left since.
    def units_are_held
      splits = security.splits.where("ex_date > ?", date).order(:ex_date).to_a
      later = from_account.trades.where(security: security).where("entries.date > ?", date).distinct.pluck("entries.date")

      [ date, *later.sort ].each do |day|
        held = units_by_security_id(on: day).fetch(security.id, 0.to_d)
        needed = splits.select { |split| split.ex_date <= day }.reduce(sent_qty) { |qty, split| Security::Split.scale(qty, split.ratio) }
        next if needed <= held

        return errors.add(:sent_qty, :not_held, held: plain_quantity([ held, 0.to_d ].max), date: I18n.l(day, format: :long))
      end
    end

    # Splits apply before the trades of their ex-date, as in the holding calculators.
    def units_by_security_id(on:)
      trades = from_account.trades.where(entries: { date: ..on }).pluck(:security_id, "entries.date", :qty).group_by(&:first)
      splits = Security::Split.where(security_id: trades.keys, ex_date: ..on).group_by(&:security_id)

      trades.to_h do |security_id, rows|
        changes = splits.fetch(security_id, []).map { |split| [ split.ex_date, 0, split.ratio ] }
        changes += rows.map { |_, traded_on, qty| [ traded_on, 1, qty ] }

        units = changes.sort_by { |change| change.first(2) }.reduce(0.to_d) do |held, (_, order, value)|
          order.zero? ? Security::Split.scale(held, value) : held + value
        end
        [ security_id, units ]
      end
    end

    # An asset without market prices is valued from the trades of its own
    # account, so the receiving account needs the source's last trade price, in
    # units of the transfer date, to not value it at zero.
    def unit_price
      priced = from_account.trades.where(security: security, entries: { date: ..date }).where("trades.price > 0")
      trade = priced.includes(:entry).order("entries.date DESC, entries.created_at DESC").first
      return Money.new(0, from_account.currency) if trade.nil? || security.prices.exists?(date: ..date)

      splits = security.splits.where(ex_date: trade.entry.date.tomorrow..date)
      Money.new(splits.reduce(trade.price) { |price, split| Security::Split.unscale(price, split.ratio) }, trade.currency)
    end

    def plain_quantity(qty)
      qty.to_s("F").delete_suffix(".0")
    end

    def create_entry(account, direction, qty, price)
      symbol = security.crypto_base_asset || security.ticker

      entry = account.entries.create!(
        name: I18n.t("crypto_transfers.entry_name.#{direction}", quantity: plain_quantity(qty.abs), symbol: symbol),
        date: date,
        amount: 0,
        currency: account.currency,
        entryable: Trade.new(
          security: security,
          qty: qty,
          price: price.amount,
          currency: price.currency.iso_code,
          investment_activity_label: Trade::TRANSFER_LABEL
        )
      )
      entry.lock_saved_attributes!
      entry.mark_user_modified!
      entry
    end
end
