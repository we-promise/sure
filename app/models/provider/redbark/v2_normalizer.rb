# frozen_string_literal: true

# Turns Redbark v2 objects into the v1 hashes the importer and processors consume, so
# both versions store the same values: account and connection ids as the v1 UUIDs,
# transaction ids without their provider tag, money as a decimal string.
module Provider::Redbark::V2Normalizer
  extend self

  ALPHABET = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
  UUID_FORMAT = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
  TRANSACTION_TAG = /\Atxn_[a-z]{2}_/

  # v2 account and connection ids are the v1 UUID written in base62, which Redbark
  # doesn't document. An id is accepted only if it matches the spec's pattern, fits
  # in 128 bits and encodes back to exactly the string received.
  def decode_id(id, prefix)
    digits = id.to_s[/\A#{prefix}_([0-9A-Za-z]{1,22})\z/, 1]
    return unless digits

    value = digits.each_char.reduce(0) { |sum, char| sum * 62 + ALPHABET.index(char) }
    return unless value < 2**128 && base62(value) == digits

    value.to_s(16).rjust(32, "0").unpack("a8a4a4a4a12").join("-")
  end

  def encode_id(uuid, prefix)
    raise ArgumentError, "not a UUID" unless uuid.to_s.match?(UUID_FORMAT)

    "#{prefix}_#{base62(uuid.delete("-").to_i(16))}"
  end

  # Integer minor units in the payload's own currency. A currency Sure doesn't know, or
  # whose minor unit isn't a power of ten (MGA, MRU), has no exact decimal form here.
  def money(payload)
    amount, code = payload&.values_at(:amount, :currency)
    return unless amount.is_a?(Integer) && code.present?

    currency = Money::Currency.new(code)
    precision = currency.default_precision
    unless currency.minor_unit_conversion == 10**precision
      Rails.logger.warn("Redbark v2: no exact decimal form for #{currency.iso_code} amounts")
      return
    end

    units, fraction = amount.abs.divmod(currency.minor_unit_conversion)
    decimals = precision.zero? ? "" : ".#{fraction.to_s.rjust(precision, "0")}"
    "#{"-" if amount.negative?}#{units}#{decimals}"
  rescue Money::Currency::UnknownCurrencyError
    Rails.logger.warn("Redbark v2: unknown currency #{code.to_s.upcase}")
    nil
  end

  def transaction_id(id)
    id&.sub(TRANSACTION_TAG, "")
  end

  def account(data)
    id = decode_id(data[:id], "acct")
    connection_id = decode_id(data[:connection], "conn")
    return unless id && connection_id

    {
      id: id,
      connectionId: connection_id,
      provider: data[:provider],
      name: data[:name],
      type: data[:type],
      institutionName: data.dig(:institution, :name),
      accountNumber: data[:account_number],
      currency: data[:currency]&.upcase,
      accountStatus: data[:status]
    }
  end

  def connection(data)
    id = decode_id(data[:id], "conn")
    return unless id

    {
      id: id,
      provider: data[:provider],
      category: data[:category],
      institutionId: data.dig(:institution, :id),
      institutionName: data.dig(:institution, :name),
      institutionLogo: data.dig(:institution, :logo),
      status: data[:status],
      lastRefreshedAt: data[:last_refreshed_at],
      createdAt: data[:created]
    }
  end

  def balance(data)
    {
      accountId: decode_id(data[:account], "acct"),
      currentBalance: money(data[:current]),
      availableBalance: money(data[:available]),
      currency: (data[:currency] || data.dig(:current, :currency))&.upcase
    }
  end

  # Every other field is v1's under a snake_case name, nested ones included.
  def account_details(data)
    data.except(:object, :account, :livemode)
      .deep_transform_keys { |key| key.to_s.camelize(:lower).to_sym }
      .merge(accountId: decode_id(data[:account], "acct"))
  end

  def transaction(data)
    {
      id: transaction_id(data[:id]),
      accountId: decode_id(data[:account], "acct"),
      status: data[:status],
      date: data[:date],
      datetime: data[:datetime],
      postDate: data[:post_date],
      postDatetime: data[:post_datetime],
      valueDate: data[:value_date],
      valueDatetime: data[:value_datetime],
      description: data[:description],
      amount: money(data[:amount]),
      direction: data[:direction],
      merchantName: data[:merchant_name],
      merchantCategoryCode: data[:merchant_category_code],
      reference: data[:reference],
      extendedDescription: data[:extended_description],
      # v1's category is the provider's code; v2's category is the user's cat_ id
      category: data[:provider_category],
      transactionCurrency: data.dig(:amount, :currency)&.upcase
    }
  end

  private

    def base62(value)
      digits = +""
      loop do
        value, remainder = value.divmod(62)
        digits.prepend(ALPHABET[remainder])
        break digits if value.zero?
      end
    end
end
