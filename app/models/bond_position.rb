# A bond held in a manual investment account, valued from its rate rather
# than a market price. Buying one books a purchase entry that moves the amount
# paid from the account's cash into the bond (see Balance::BaseCalculator);
# the bond's accrued value then counts toward the account's holdings each day
# (Balance::SyncCache#get_holdings_value). At maturity it settles: a settlement
# entry moves its maturity value back into cash and the bond closes, after
# which it is read-only.
class BondPosition < ApplicationRecord
  SUBTYPES = %w[zero_coupon fixed_coupon].freeze
  COUPON_FREQUENCIES = BondPosition::Accrual::PERIOD_MONTHS.keys.freeze

  # The key in a purchase or settlement entry's Transaction#extra that names
  # its bond.
  ENTRY_EXTRA_KEY = "bond_position_id".freeze
  # Marks the settlement entry, which carries ENTRY_EXTRA_KEY too.
  SETTLEMENT_EXTRA_KEY = "bond_settlement".freeze

  belongs_to :account
  # Created with the position in save_with_purchase_entry!; the column is NOT
  # NULL, and deleting the entry deletes the position.
  belongs_to :entry, optional: true, inverse_of: :bond_position
  # Booked when the bond settles (settle_if_matured!).
  belongs_to :settlement_entry, class_name: "Entry", optional: true, inverse_of: :settled_bond_position

  scope :open, -> { where(closed_on: nil) }

  after_destroy :destroy_other_entries

  before_validation :apply_product
  before_validation :pay_zero_coupon_at_maturity
  before_validation :assign_maturity_date

  validates :purchased_on, presence: true
  validates :amount, numericality: { greater_than: 0 }
  validates :interest_rate, numericality: { greater_than_or_equal_to: 0 }
  validates :term_months, numericality: { only_integer: true, greater_than: 0 }
  validates :subtype, inclusion: { in: SUBTYPES }
  validates :coupon_frequency, inclusion: { in: COUPON_FREQUENCIES }
  validates :product_code, inclusion: { in: BondPosition::Catalog.codes }, allow_blank: true
  validates :cusip, length: { maximum: 9 }, allow_blank: true
  validates :isin, length: { maximum: 12 }, allow_blank: true

  # Holds the account's row lock from the eligibility check until the purchase
  # commits. Linking a provider (AccountProvider) and changing the account's
  # currency take the same lock, so neither can slip in between.
  def save_with_purchase_entry!
    transaction do
      account.lock!
      unless account.supports_bond_positions?
        errors.add(:base, :unsupported_account)
        raise ActiveRecord::RecordInvalid, self
      end

      self.id ||= SecureRandom.uuid
      validate!

      self.entry = account.entries.create!(
        date: purchased_on,
        name: purchase_entry_name,
        amount: amount,
        currency: account.currency,
        entryable: Transaction.new(kind: "funds_movement", extra: { ENTRY_EXTRA_KEY => id })
      )
      entry.lock_saved_attributes!
      entry.mark_user_modified!
      save!
      settle_if_matured!
    end
  end

  # A settled bond's settlement entry was booked from its terms, so it no
  # longer changes. A bond corrected to a maturity already past settles now.
  def update_with_purchase_entry!(attributes)
    with_lock do
      if settled?
        errors.add(:base, :settled)
        raise ActiveRecord::RecordInvalid, self
      end

      update!(attributes)

      entry.bond_position_write = true
      entry.update!(
        date: purchased_on,
        amount: amount,
        name: generated_purchase_entry_name?(entry.name) ? purchase_entry_name : entry.name
      )
      entry.lock_saved_attributes!
      entry.mark_user_modified!
      settle_if_matured!
    end
  end

  # The purchase entry owns the position (Entry has_one :bond_position,
  # dependent: :destroy), so removing the entry removes the bond, and the bond
  # takes its settlement entry with it (destroy_other_entries).
  def destroy_with_purchase_entry!
    with_lock { entry.destroy! }
  end

  # Books the settlement once the bond has matured: an entry dated the
  # maturity date moves the maturity value into cash, and the bond stops
  # counting toward holdings from that date (held_on?). Returns whether it
  # settled now. Callers outside a bond save sync the account afterwards.
  def settle_if_matured!(on: Date.current)
    with_lock do
      next false if settled? || !matured?(on:)

      value = estimated_current_value(on: maturity_date).round(4)
      self.settlement_entry = account.entries.create!(
        date: maturity_date,
        name: I18n.t("bond_positions.activity.settlement_name", name: display_name),
        amount: -value,
        currency: account.currency,
        entryable: Transaction.new(
          kind: "funds_movement",
          extra: { ENTRY_EXTRA_KEY => id, SETTLEMENT_EXTRA_KEY => true }
        )
      )
      settlement_entry.lock_saved_attributes!
      settlement_entry.mark_user_modified!
      update!(closed_on: maturity_date)
      true
    end
  end

  def settled?
    closed_on.present?
  end

  def product
    BondPosition::Catalog.find(product_code)
  end

  # A position counts toward the account's holdings from its purchase date
  # until the day it settles, when its value moves to cash.
  def held_on?(date)
    return false if purchased_on.blank? || date < purchased_on

    closed_on.nil? || date < closed_on
  end

  def matured?(on: Date.current)
    on >= maturity_date
  end

  def estimated_current_value(on: Date.current)
    accrual.value_on(on)
  end

  def current_value_money(on: Date.current)
    Money.new(estimated_current_value(on:), account.currency)
  end

  # Accrued return against the amount paid, for the holdings list.
  def trend(on: Date.current)
    Trend.new(current: current_value_money(on:), previous: Money.new(amount, account.currency))
  end

  # Share of the account's total value, as a percentage.
  def weight(on: Date.current)
    return 0 if account.balance.zero?

    current_value_money(on:).amount / account.balance * 100
  end

  # The accrual periods from the purchase date through `on`.
  def accrual_history(on: Date.current)
    accrual.periods(through: on)
  end

  def subtype_label(subtype_value = subtype)
    I18n.t("bond_positions.subtypes.#{subtype_value}")
  end

  # The product's name when the bond has one, otherwise its type.
  def display_name
    product&.label || subtype_label
  end

  private
    # Deleting either entry deletes the bond; the bond then removes the other
    # one, so no cash movement is left behind without its bond.
    def destroy_other_entries
      via = destroyed_by_association&.name
      ids = [ (entry_id unless via == :bond_position), (settlement_entry_id unless via == :settled_bond_position) ].compact
      Entry.where(id: ids).find_each(&:destroy!)
    end

    def accrual
      key = [ amount, interest_rate, purchased_on, maturity_date, coupon_frequency ]
      @accrual = nil unless @accrual_key == key
      @accrual_key = key
      @accrual ||= BondPosition::Accrual.new(
        principal: amount,
        annual_rate: interest_rate.to_d / 100,
        start_on: purchased_on,
        end_on: maturity_date,
        coupon_frequency: coupon_frequency
      )
    end

    # A product fixes the bond's type, term and coupon schedule; the form
    # shows those fields locked while one is selected.
    def apply_product
      return if product.nil?

      self.subtype = product.subtype
      self.term_months = product.term_months
      self.coupon_frequency = product.coupon_frequency
    end

    def pay_zero_coupon_at_maturity
      self.coupon_frequency = "at_maturity" if subtype == "zero_coupon"
    end

    def assign_maturity_date
      return if purchased_on.blank? || term_months.blank?

      self.maturity_date = product ? product.maturity_date_for(purchased_on) : purchased_on + term_months.to_i.months
    end

    def purchase_entry_name
      I18n.t("bond_positions.activity.purchase_name", name: display_name)
    end

    # A name the user gave the purchase entry is kept. Only one generated
    # from the bond's previous product or type, in any locale, follows it.
    def generated_purchase_entry_name?(name)
      previous_product = BondPosition::Catalog.find(product_code_before_last_save)
      previous_subtype = subtype_before_last_save || subtype

      I18n.available_locales.any? do |locale|
        previous_names = [
          (I18n.t("bond_positions.products.#{previous_product.code}", locale:, default: nil) if previous_product),
          I18n.t("bond_positions.subtypes.#{previous_subtype}", locale:, default: nil)
        ].compact

        previous_names.any? do |previous_name|
          name == I18n.t("bond_positions.activity.purchase_name", name: previous_name, locale:, default: "")
        end
      end
    end
end
