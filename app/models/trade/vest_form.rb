# Records an RSU vest, entered on one form, as the entries it is made of:
#
# - the shares received, at the price they vested at, paid for from cash as a
#   buy would be, so the lot costs that price;
# - the gross pay they were, (received + withheld) x price, as income;
# - the taxes withheld from that pay, one entry per paystub line, each in its
#   own category.
#
# Cash nets to the pay left after the shares and the taxes: nothing, when the
# taxes are exactly the withheld shares. The cash flow reads the income and
# taxes as it reads a paycheck, and the investment returns read them as money
# in and out from outside (Contribution, Withdrawal), with the shares internal.
#
# The income and tax entries point at the vest's entry (Entry#vest_entry), so
# opening any of them opens this form. Saving updates them in place, so what
# the user added to one (notes, tags, attachments) stays.
class Trade::VestForm
  include ActiveModel::Model

  INCOME_LABEL = "Contribution".freeze
  TAX_LABEL = "Withdrawal".freeze

  # id is the tax entry the line was read from, so a saved line updates that
  # entry whatever lines around it were cleared. amount_text is a typed
  # amount that isn't a number, kept as typed so the form shows it again and
  # the line still counts as filled.
  TaxLine = Data.define(:id, :name, :category_id, :amount, :amount_text) do
    def initialize(id: nil, name: "", category_id: nil, amount: nil, amount_text: nil) = super
  end

  attr_accessor :account, :date, :ticker, :manual_ticker, :vested_qty, :units_withheld, :price,
                :income_category_id, :sold_qty, :sold_price, :sold_fee
  # Set when the price field holds the close the form looked up rather than
  # one the user entered, so the form shown again after an error keeps
  # following the date and ticker.
  attr_accessor :price_looked_up
  # A tax the form generated rather than one typed in, as a line without its
  # amount, so a reopened vest works the amount out again and keeps the rest.
  attr_accessor :generated_tax
  # The generated tax's entry as the form showed it, so a save from a page
  # opened before another save typed over that tax still edits its entry.
  attr_accessor :generated_tax_id
  # The version of the vest the form was opened on (version_of), sent back with
  # a save, so one from a page opened before another save is refused.
  attr_writer :version
  attr_reader :entry, :tax_lines, :excluded

  validates :date, presence: true
  validates :vested_qty, numericality: { greater_than: 0 }
  validates :price, numericality: { greater_than: 0 }, allow_blank: true
  # Only a new vest falls back to the close; a saved one keeps the price it has.
  validates :price, presence: true, if: :persisted?
  validate :vest_price_known
  validates :units_withheld, numericality: { greater_than_or_equal_to: 0 }, allow_blank: true
  validate :account_holds_investments
  validate :security_named, unless: :entry
  validate :tax_lines_have_amounts
  validate :tax_lines_name_each_entry_once
  validate :withheld_within_vested
  validate :price_kept
  validate :values_fit_columns
  validates :sold_qty, numericality: { greater_than_or_equal_to: 0 }, allow_blank: true
  # A sale's price and fee count only with shares sold, so clearing the shares
  # removes the sale whatever is left in them.
  validates :sold_fee, numericality: { greater_than_or_equal_to: 0 }, allow_blank: true, if: :sold?
  validates :sold_price, numericality: { greater_than: 0 }, allow_blank: true, if: :sold?
  validate :sold_within_received

  # The form for a vest already recorded, filled in from its entries.
  def self.for(entry)
    trade = entry.trade
    income, taxes, sale = parts_of(entry)
    generated = generated_tax_of(entry, taxes)

    new(
      entry: entry,
      account: entry.account,
      date: entry.date,
      vested_qty: trade.qty + trade.units_withheld.to_d,
      units_withheld: trade.units_withheld,
      price: trade.price,
      income_category_id: income&.entryable&.category_id,
      excluded: income&.excluded,
      tax_lines: generated ? [] : taxes.map { |tax| { id: tax.id, name: tax.name, category_id: tax.entryable.category_id, amount: tax.amount } },
      generated_tax: generated,
      sold_qty: sale&.trade&.qty&.abs,
      sold_price: sale&.trade&.price,
      sold_fee: sale&.trade&.fee
    )
  end

  # The vest's one tax, as a line without its amount, when the form generated it.
  def self.generated_tax_of(entry, taxes)
    tax_line_of(taxes.first) if entry.trade.taxes_generated? && taxes.one?
  end

  # A tax entry as a line without its amount.
  def self.tax_line_of(tax)
    TaxLine.new(id: tax.id, name: tax.name, category_id: tax.entryable.category_id)
  end

  # The vest's income entry, its tax entries (oldest first, told apart by
  # their labels), and its sale of shares for taxes, if any.
  def self.parts_of(entry)
    parts = entry.vest_parts.includes(:entryable).order(:created_at).to_a
    labelled = ->(label) { parts.select { |part| part.transaction? && part.entryable.investment_activity_label == label } }
    [ labelled.(INCOME_LABEL).first, labelled.(TAX_LABEL), parts.find(&:trade?) ]
  end

  # Changes whenever a value the form shows does, in the vest or any part of
  # it, but not with their notes or attachments, which are saved on their own.
  def self.version_of(entry)
    saved = [ entry, *entry.vest_parts.includes(:entryable).order(:id) ].map do |part|
      part.attributes.slice("id", "name", "date", "amount", "excluded")
          .merge(part.entryable.attributes.slice("qty", "price", "fee", "units_withheld", "category_id"))
    end
    Digest::SHA256.hexdigest([ entry.trade.taxes_generated?, *saved ].to_json)
  end

  def initialize(entry: nil, tax_lines: [], **attrs)
    @entry = entry
    self.tax_lines = tax_lines
    super(**attrs)
  end

  def tax_lines=(lines)
    lines = lines.values if lines.respond_to?(:values) && !lines.is_a?(Array)
    @tax_lines = Array(lines).map do |line|
      line = line.to_h.symbolize_keys
      amount = BigDecimal(line[:amount].to_s.strip, exception: false) if line[:amount].present?
      amount = nil unless amount&.finite?
      TaxLine.new(id: line[:id].presence, name: line[:name].to_s.strip, category_id: line[:category_id].presence,
                  amount: amount, amount_text: (line[:amount].to_s if line[:amount].present? && amount.nil?))
    end
  end

  def persisted?
    entry.present?
  end

  def version
    @version.presence || (self.class.version_of(entry) if entry)
  end

  # Keeps the income and every tax out of budgets and reports, as excluding a
  # transaction does, for a paystub import that already records them. They
  # still move the account's balance.
  def excluded=(value)
    @excluded = ActiveModel::Type::Boolean.new.cast(value) || false
  end

  # A vest keeps the currency it was recorded in. A new one is in the currency
  # picked for its price, as a buy is, so its lot, pay, and taxes read as the
  # statement does, and the holdings convert them at the day's rate.
  def currency
    entry&.currency || @currency || account.currency
  end

  # A code the picker doesn't offer leaves the account's currency.
  def currency=(code)
    @currency = Money::Currency.new(code.to_s).iso_code
  rescue Money::Currency::UnknownCurrencyError
    @currency = nil
  end

  # The quantities and price as the vest's trade keeps them, so a reopened
  # vest, read back from that trade, saves the same amounts again.
  # The shares vested are rounded before the withheld ones come off, so the
  # two rounded the same way can't leave a sliver below zero.
  def received_qty
    in_trade(:qty, in_trade(:qty, vested_qty.to_d) - withheld_qty)
  end

  def withheld_qty
    in_trade(:units_withheld, units_withheld.to_d)
  end

  # Left empty, the price is the security's close on the vest date.
  def vest_price
    in_trade(:price, price.present? ? price.to_d : vest_day_close.to_d)
  end

  # The security's close on the vest date, in the vest's currency, or nil.
  # A close for another day doesn't count: neither a provider's, as for a
  # weekend, nor a stored row the importer carried forward to this date.
  # lookup_only, as the form showing it (VestsController#close) asks for,
  # finds only securities Sure already has and stores no price it fetches.
  def vest_day_close(lookup_only: false)
    key = [ entry&.id, ticker, manual_ticker, date, currency, lookup_only ]
    return @vest_day_close if @vest_day_close_key == key

    @vest_day_close_key = key
    day = ActiveModel::Type::Date.new.cast(date)
    listed = listed_security(lookup_only: lookup_only) if day
    close = listed&.prices&.find_by(date: day, currency: currency) || listed&.find_or_fetch_price(date: day, cache: !lookup_only)
    @vest_day_close = (close.price.to_d if close && close_on?(close, day))
  end

  def shares_value
    received_qty * vest_price
  end

  def gross_pay
    (received_qty + withheld_qty) * vest_price
  end

  # The tax lines saved: those with an amount, or, when none has one, the
  # withheld shares' value as one line.
  def taxes
    entered = tax_lines.select(&:amount)
    return taking_over_generated(entered) if entered.any?

    default = stored(gross_pay) - stored(shares_value) + sale_proceeds
    default.positive? ? [ (generated_tax || TaxLine.new).with(amount: default) ] : []
  end

  # Each tax as its entry keeps it, as they round one by one when saved.
  def taxes_total
    taxes.sum(BigDecimal("0")) { |tax| stored(tax.amount) }
  end

  # Pay left in the account as cash once the shares and taxes are taken out.
  def cash_left
    stored(gross_pay) - taxes_total - stored(shares_value) + sale_proceeds
  end

  def sold?
    sale_qty.positive?
  end

  # What the shares sold for taxes brought in, after the sale's fee, from the
  # quantity, price, and fee as the sale's trade keeps them.
  def sale_proceeds
    sold? ? stored(sale_qty * sale_price - sale_fee) : 0
  end

  def sale_price
    in_trade(:price, sold_price.presence&.to_d || vest_price)
  end

  # The tax lines to show: those entered, or one blank line to fill in. The
  # form adds more as they're needed.
  def tax_lines_for_form
    tax_lines.reject { |line| blank_line?(line) }.presence || [ TaxLine.new ]
  end

  def save
    # A picked ticker's close is read from its security, so a vest priced at it
    # is checked once that can be resolved.
    priced_at_picked = !entry && price.blank? && ticker.present?
    return false unless priced_at_picked || valid?

    # The security is resolved in here, so a save that fails takes one it added
    # with it, inside a caller's transaction too.
    recorded = Entry.transaction(requires_new: true) do
      raise ActiveRecord::Rollback if priced_at_picked && !valid?

      # A tax-only save doesn't update the vest row, so lock it: a second save
      # of the same vest waits here and then reads the first save's taxes. The
      # parts are locked with it, in the order deleting them takes them.
      if entry
        Entry.lock_with_transfers!([ entry.id, *entry.vest_parts.ids ])
        entry.reload
        if version != self.class.version_of(entry)
          errors.add(:base, I18n.t("vests.form.changed_since_opened"))
          raise ActiveRecord::Rollback
        end
      end
      income, old_taxes, sale = entry ? self.class.parts_of(entry) : [ nil, [], nil ]
      # Read under the lock, so a save that waited takes over the tax the
      # first save generated instead of replacing it, or the tax this form
      # showed as generated, which that save may have typed over since.
      if entry
        shown = old_taxes.find { |tax| tax.id == generated_tax_id } if generated_tax_id.present?
        self.generated_tax = self.class.generated_tax_of(entry, old_taxes) || (self.class.tax_line_of(shown) if shown)
      end
      vest = entry || new_vest
      raise ActiveRecord::Rollback unless vest

      vest.assign_attributes(name: Trade.build_name("vest", received_qty, vest.trade.security.ticker), date: date, amount: shares_value, currency: currency)
      vest.trade.assign_attributes(
        qty: received_qty, price: vest_price, fee: 0, currency: currency,
        units_withheld: (withheld_qty if units_withheld.present?), investment_activity_label: Trade::VEST_LABEL
      )
      vest.trade.taxes_generated = tax_lines.none?(&:amount)
      vest.vest_write = true
      vest.save!

      parts = [ write_part(vest, income, name: I18n.t("vests.entries.income", ticker: vest.trade.security.ticker),
                           category_id: income_category_id, amount: -gross_pay, label: INCOME_LABEL) ]
      parts += taxes.map do |tax|
        write_part(vest, old_taxes.find { |old| old.id == tax.id }, name: tax_entry_name(tax),
                   category_id: tax.category_id, amount: tax.amount, label: TAX_LABEL)
      end
      # Locked above with the vest; vest_write lets a part go on its own.
      (old_taxes - parts).each do |removed|
        removed.vest_write = true
        removed.destroy!
      end
      if sold?
        parts << write_sale(vest, sale)
      elsif sale
        sale.vest_write = true
        sale.destroy!
      end

      [ vest, *parts ].each do |saved|
        saved.lock_saved_attributes!
        saved.mark_user_modified!
      end
      @entry = vest
    end
    return false unless recorded

    @entry.sync_account_later
    true
  rescue ActiveRecord::RecordInvalid => e
    errors.add(:base, e.record.errors.full_messages.to_sentence)
    false
  end

  private
    # The first line typed over a generated tax takes over its entry, so the
    # entry keeps its notes and attachments.
    def taking_over_generated(lines)
      index = lines.index { |line| line.id.nil? }
      return lines unless generated_tax && index && lines.none? { |line| line.id == generated_tax.id }

      lines.dup.tap { |taken| taken[index] = taken[index].with(id: generated_tax.id) }
    end

    # A value as the trade column keeps it.
    def in_trade(column, value)
      value.round(Trade.columns_hash[column.to_s].scale)
    end

    # An amount as the entries keep it, so the vest's entries, each rounded
    # when saved, still net to zero.
    def stored(amount)
      amount.round(Entry.columns_hash["amount"].scale)
    end

    # The sale of shares for taxes, from the vest's own lot where the account
    # sells by fifo (under average every lot is relieved pro rata).
    def write_sale(vest, sale)
      sale ||= vest.vest_parts.build(entryable: Trade.new(security: vest.trade.security))
      sale.vest_write = true
      sale.assign_attributes(account: account, date: date, name: Trade.build_name("sell", sale_qty, vest.trade.security.ticker),
                             amount: -sale_proceeds, currency: currency)
      sale.trade.assign_attributes(qty: -sale_qty, price: sale_price, fee: sale_fee, currency: currency,
                                   investment_activity_label: "Sell", lot_source_entry_id: (vest.id if account.cost_basis_fifo?))
      sale.save!
      sale
    end

    # Updates an income or tax entry in place, or adds it when there is none.
    def write_part(vest, part, name:, category_id:, amount:, label:)
      part ||= vest.vest_parts.build(entryable: Transaction.new)
      part.vest_write = true
      part.assign_attributes(account: account, date: date, name: name, amount: amount, currency: currency, excluded: excluded || false)
      part.entryable.assign_attributes(category: family_category(category_id), investment_activity_label: label)
      part.save!
      part
    end

    # A tax with no name typed is called what its category shows as, as the form fills it in.
    def tax_entry_name(tax)
      tax.name.presence || family_category(tax.category_id)&.display_name || I18n.t("vests.entries.taxes_withheld")
    end

    # Only the family's own categories; an id from anywhere else is no category.
    def family_category(id)
      account.family.categories.find_by(id: id) if id.present?
    end

    # Saves a security new to Sure, so only save's transaction may call it.
    def security
      return @security if defined?(@security)

      @security = Security::Resolver.from_form(ticker: ticker, manual_ticker: manual_ticker)
    end

    # A ticker that can't be read, as a crafted one, names no security.
    def new_vest
      return account.entries.new(entryable: Trade.new(security: security)) if security

      add_security_required
      nil
    end

    def blank_line?(line)
      line.name.blank? && line.category_id.blank? && line.amount.nil? && line.amount_text.nil?
    end

    def account_holds_investments
      errors.add(:base, I18n.t("vests.form.investment_account_required")) unless account&.investment?
    end

    def security_named
      add_security_required if ticker.blank? && manual_ticker.blank?
    end

    def add_security_required
      errors.add(:base, I18n.t("vests.form.security_required"))
    end

    def sold_within_received
      # A quantity or price above zero that rounds to zero would drop the sale
      # or sell for nothing.
      return errors.add(:base, I18n.t("vests.form.sold_too_small")) if sold_qty.to_d.positive? && !sold?
      return unless sold?
      return errors.add(:base, I18n.t("vests.form.sold_too_small")) if sold_price.to_d.positive? && sale_price.zero?

      errors.add(:base, I18n.t("vests.form.sold_exceeds_received")) if sale_qty > received_qty
      errors.add(:base, I18n.t("vests.form.sold_fee_exceeds_proceeds")) if sale_fee > sale_qty * sale_price
    end

    def sale_qty
      in_trade(:qty, sold_qty.to_d)
    end

    def sale_fee
      in_trade(:fee, sold_fee.to_d)
    end

    # A vest can withhold every share: its trade then has no shares, as a
    # dividend's has none, and adds no lot, while the pay and its taxes are
    # recorded as for any vest. One with no shares and no pay records nothing.
    def withheld_within_vested
      if received_qty.negative?
        errors.add(:base, I18n.t("vests.form.withheld_exceeds_vested"))
      elsif received_qty.zero? && stored(gross_pay).zero?
        errors.add(:base, I18n.t("vests.form.vested_too_small"))
      end
    end

    # A price above zero that rounds to zero as stored would record shares
    # worth nothing.
    def price_kept
      errors.add(:base, I18n.t("vests.form.price_too_small")) if price.to_d.positive? && vest_price.zero?
    end

    # A price left empty needs a close to stand in for it.
    def vest_price_known
      errors.add(:base, I18n.t("vests.form.price_unknown")) if !persisted? && price.blank? && vest_price.zero?
    end

    # Whether a price, stored or from a provider, can stand in for the day's
    # close: a positive one for that day, in the vest's currency, that the
    # importer didn't carry forward. Only a stored price knows the last.
    def close_on?(price, day)
      price.date == day && price.currency == currency && price.price.to_d.positive? && !price.try(:carried_forward?)
    end

    # The security whose close stands in for an empty price: the vest's own,
    # or the one the ticker names. A save resolves it as the vest will record
    # it; a lookup, and any typed ticker, finds it only if Sure already has it,
    # the way Security::Resolver looks first, so a typo shown a close isn't
    # saved as a security. A picked price provider and an old exchange code's
    # current one are set on it unsaved, so the close shown is the one a save,
    # which does store them, would use.
    def listed_security(lookup_only:)
      return entry.trade.security if entry
      return security if ticker.present? && !lookup_only

      parsed = ticker.present? ? Security.parse_combobox_id(ticker) : { ticker: manual_ticker }
      return if parsed[:ticker].blank?

      listed = Security.find_by_ticker_and_exchange(ticker: parsed[:ticker].strip.upcase,
                                                    exchange_operating_mic: Security.canonical_exchange_operating_mic(parsed[:exchange_operating_mic]),
                                                    save_upgrade: false)
      picked_provider = Security::Resolver.validated_price_provider(parsed[:price_provider])
      listed.price_provider = picked_provider if listed && picked_provider
      listed
    end

    # A value with more whole digits than its column holds would fail the
    # save in the database rather than here.
    def values_fit_columns
      fits = stored_trade_values.all? { |column, value| fits?(Trade, column, value) } &&
             stored_amounts.all? { |amount| fits?(Entry, :amount, stored(amount)) }
      errors.add(:base, I18n.t("vests.form.too_large")) unless fits
    end

    def stored_trade_values
      sale = sold? ? [ [ :qty, sale_qty ], [ :price, sale_price ], [ :fee, sale_fee ] ] : []
      [ [ :qty, received_qty ], [ :units_withheld, withheld_qty ], [ :price, vest_price ], *sale ]
    end

    def stored_amounts
      [ shares_value, gross_pay, sale_proceeds, *taxes.map(&:amount) ]
    end

    def fits?(model, column, value)
      column = model.columns_hash[column.to_s]
      value.abs < BigDecimal(10)**(column.precision - column.scale)
    end

    # Two lines naming one entry would save only the last, while the totals
    # counted both.
    def tax_lines_name_each_entry_once
      ids = tax_lines.filter_map(&:id)
      errors.add(:base, I18n.t("vests.form.tax_line_repeated")) if ids.uniq.size < ids.size
    end

    # A tax line needs an amount once anything else is filled in, a number
    # (BigDecimal, so "300oops" isn't read as 300), and money out, never in.
    def tax_lines_have_amounts
      amounts = tax_lines.reject { |line| blank_line?(line) }.map(&:amount)
      errors.add(:base, I18n.t("vests.form.tax_amount_required")) if amounts.any?(&:nil?)
      errors.add(:base, I18n.t("vests.form.tax_amount_negative")) if amounts.compact.any?(&:negative?)
    end
end
