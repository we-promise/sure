# frozen_string_literal: true

class BunqAccount::Transactions::Processor
  include BunqAccount::DataHelpers

  # Joins the payee and the payment's own text, as SimpleFIN and Plaid do.
  NAME_SEPARATOR = " - "
  # entries.name is a varchar(255); the combined name has to fit it.
  NAME_LIMIT = 255

  attr_reader :bunq_account

  def initialize(bunq_account)
    @bunq_account = bunq_account
  end

  def process
    unless bunq_account.raw_transactions_payload.present?
      Rails.logger.info "BunqAccount::Transactions::Processor - No transactions in raw_transactions_payload for bunq_account #{bunq_account.id}"
      return { success: true, total: 0, imported: 0, failed: 0, errors: [] }
    end

    total_count = bunq_account.raw_transactions_payload.count
    Rails.logger.info "BunqAccount::Transactions::Processor - Processing #{total_count} transactions for bunq_account #{bunq_account.id}"

    imported_count = 0
    failed_count = 0
    errors = []

    # Each entry is processed inside a transaction, but to avoid locking up the DB when
    # there are hundreds or thousands of transactions, we process them individually.
    bunq_account.raw_transactions_payload.each_with_index do |transaction_data, index|
      begin
        result = process_transaction(transaction_data)

        if result.nil?
          # Transaction was skipped (e.g., no linked account or blank external_id)
          failed_count += 1
          transaction_id = transaction_data.try(:[], :id) || transaction_data.try(:[], "id") || "unknown"
          errors << { index: index, transaction_id: transaction_id, error: "Skipped" }
        else
          imported_count += 1
        end
      rescue ArgumentError => e
        # Validation error - log and continue
        failed_count += 1
        transaction_id = transaction_data.try(:[], :id) || transaction_data.try(:[], "id") || "unknown"
        error_message = "Validation error: #{e.message}"
        Rails.logger.error "BunqAccount::Transactions::Processor - #{error_message} (transaction #{transaction_id})"
        errors << { index: index, transaction_id: transaction_id, error: error_message }
      rescue => e
        # Unexpected error - log with full context and continue
        failed_count += 1
        transaction_id = transaction_data.try(:[], :id) || transaction_data.try(:[], "id") || "unknown"
        error_message = "#{e.class}: #{e.message}"
        Rails.logger.error "BunqAccount::Transactions::Processor - Error processing transaction #{transaction_id}: #{error_message}"
        Rails.logger.error e.backtrace.join("\n")
        errors << { index: index, transaction_id: transaction_id, error: error_message }
      end
    end

    result = {
      success: failed_count == 0,
      total: total_count,
      imported: imported_count,
      failed: failed_count,
      errors: errors
    }

    if failed_count > 0
      Rails.logger.warn "BunqAccount::Transactions::Processor - Completed with #{failed_count} failures out of #{total_count} transactions"
    else
      Rails.logger.info "BunqAccount::Transactions::Processor - Successfully processed #{imported_count} transactions"
    end

    result
  end

  private

    def account
      @bunq_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def process_transaction(transaction_data)
      return nil unless account.present?

      data = transaction_data.with_indifferent_access

      external_id = data[:id].to_s
      return nil if external_id.blank?

      amount = parse_transaction_amount(data)
      return nil if amount.nil?

      # bunq dates arrive as "2025-07-21 09:16:50.008916" in UTC.
      date = parse_date(data[:created], family: account&.family)
      return nil if date.nil?

      currency = payment_currency(data)
      name, notes = entry_name(data)

      Rails.logger.info "BunqAccount::Transactions::Processor - Importing transaction: id=#{external_id} amount=#{amount} date=#{date}"

      # `replace_extra_namespaces` makes the bunq namespace a snapshot of what this
      # sync reported, so a field bunq stops sending does not linger on the entry.
      import_adapter.import_transaction(
        external_id: external_id,
        amount: amount,
        currency: currency,
        date: date,
        name: name,
        notes: notes,
        source: "bunq",
        merchant: merchant(data),
        extra: build_extra_metadata(data, date: date),
        replace_extra_namespaces: [ "bunq" ]
      )
    end

    # bunq reports a payment from the account's own point of view: money leaving
    # is negative ("-0.10" for a payment sent). Sure stores the opposite sign —
    # positive is an expense, negative is income — so the amount is negated.
    def parse_transaction_amount(data)
      value = data[:amount].is_a?(Hash) ? data.dig(:amount, :value) : data[:amount]
      amount = parse_decimal(value)
      return nil if amount.nil?

      -amount
    end

    def payment_currency(data)
      (data[:amount].is_a?(Hash) && data.dig(:amount, :currency)).presence ||
        account.currency
    end

    # bunq splits a payment into the payee (`counterparty_alias`) and the text the
    # payer wrote into `description`. Neither half is a usable title alone: the
    # description is often pure bookkeeping ("Kundennummer: … Rechnungsnummer: …")
    # and the payee alone collapses every invoice from one issuer into one name.
    # Combining them follows SimplefinEntry::Processor and PlaidEntry::Processor.
    #
    # Two cases keep the description by itself: a move between this connection's own
    # accounts, where bunq names the counterparty after the holder, and a payment
    # whose two halves are the same text.
    #
    # When the description does not fit the name column, the payee is kept whole and
    # the description is cut, and the full text is returned as notes so nothing is
    # lost: the cut part is exactly the invoice number a person looks for.
    #
    # @return [Array(String, String|nil)] the entry name and provider notes
    def entry_name(data)
      payee = own_account?(data) ? nil : counterparty_name(data).presence
      description = data[:description].to_s.strip

      # A move between the connection's own accounts is named after the holder, which
      # says nothing about the move — unless the payment carries no description, and
      # the holder's name is then all there is to name the row by.
      return [ counterparty_name(data).presence || "Transaction", nil ] if payee.blank? && description.blank?
      return [ description, nil ] if payee.blank? || payee.casecmp?(description)
      return [ payee, nil ] if description.blank?

      room = NAME_LIMIT - payee.length - NAME_SEPARATOR.length
      return [ payee[0, NAME_LIMIT - 1] + "…", description ] if room < 1
      return [ "#{payee}#{NAME_SEPARATOR}#{description}", nil ] if description.length <= room

      [ "#{payee}#{NAME_SEPARATOR}#{description[0, room - 1]}…", description ]
    end

    # The counterparty's display name is bunq's own label for the payee. A bunq user
    # without a display name still carries a `label_user` name, which is the same
    # person and a better name than none.
    def counterparty_name(data)
      counterparty(data)[:display_name].presence ||
        counterparty(data).dig(:label_user, :display_name).presence
    end

    # The merchant for an entry, following the other providers: a payment's
    # counterparty is the payee, and the display name is the name it is known by.
    #
    # Two cases stay merchant-less:
    # - a payment to another of this connection's own accounts. bunq names the
    #   counterparty after the account holder there, so a merchant would collect the
    #   user's own name; those rows are transfers, not purchases.
    # - the payments bunq sends without a counterparty alias at all.
    #
    # `is_light` aliases (a bunq.me contact, no bank account behind it) do get a
    # merchant: Sure's merchant is "the payee or vendor", which such a payment has.
    def merchant(data)
      name = counterparty_name(data).to_s.strip
      return nil if name.blank? || own_account?(data)
      # A private person, not a shop: bunq marks a counterparty that is another bunq
      # user with `label_user`. Merchant is Sure's "payee or vendor" list shared by
      # the whole family, and a person's name there says nothing about spending and
      # collects one row per person ever paid. The name still names the entry.
      return nil if person_counterparty?(data)

      @merchants ||= {}
      @merchants.fetch(name.downcase) { @merchants[name.downcase] = create_merchant(name) }
    end

    def create_merchant(name)
      import_adapter.find_or_create_merchant(
        provider_merchant_id: "bunq_merchant_#{Digest::SHA256.hexdigest(name.downcase)}",
        name: name,
        source: "bunq"
      )
    rescue ActiveRecord::RecordInvalid => e
      # One unusable merchant name must not cost the entry its import.
      Rails.logger.error "BunqAccount::Transactions::Processor - Failed to create merchant '#{name}': #{e.message}"
      nil
    end

    # bunq reports a move between two of the user's own monetary accounts as a normal
    # payment whose counterparty is the holder, so recognising the counterparty IBAN
    # as one of this connection's accounts is what tells a transfer from a purchase.
    def own_account?(data)
      iban = counterparty(data)[:iban].to_s
      iban.present? && own_account_numbers.include?(iban)
    end

    def own_account_numbers
      @own_account_numbers ||= begin
        numbers = bunq_account.bunq_item&.bunq_accounts&.pluck(:account_number) || []
        (numbers + [ bunq_account.account_number ]).compact_blank.to_set
      end
    end

    def build_extra_metadata(data, date:)
      {
        "bunq" => {
          "id" => data[:id],
          "type" => data[:type],
          "sub_type" => data[:sub_type],
          "description" => data[:description],
          "merchant_reference" => data[:merchant_reference],
          "counterparty_name" => counterparty(data)[:display_name],
          "counterparty_iban" => counterparty(data)[:iban],
          "counterparty_country" => counterparty(data)[:country],
          "counterparty_label_user" => counterparty(data).dig(:label_user, :display_name),
          "counterparty_avatar_uuid" => counterparty(data).dig(:avatar, :uuid),
          "merchant_category_code" => counterparty(data)[:merchant_category_code],
          "is_light" => counterparty(data)[:is_light],
          "balance_after_mutation" => balance_after_mutation(data)
        }.merge(fx_metadata(data, date: date)).compact
      }
    end

    # BigDecimal#to_s writes 9.99 as "0.999e1"; the metadata is read by people and by
    # other code as a plain decimal string.
    def decimal_string(amount)
      return nil if amount.nil?

      amount.is_a?(BigDecimal) ? amount.to_s("F") : amount.to_s
    end

    def counterparty(data)
      @counterparties ||= {}
      @counterparties[data[:id]] ||= (data[:counterparty_alias].is_a?(Hash) ? data[:counterparty_alias] : {})
    end

    # bunq names a counterparty that is another bunq user (a person, or one of our own
    # accounts) in `label_user`; a merchant's alias carries no such label.
    def person_counterparty?(data)
      counterparty(data).key?(:label_user) || counterparty(data).key?("label_user")
    end

    def balance_after_mutation(data)
      mutation = data[:balance_after_mutation]
      mutation[:value] if mutation.is_a?(Hash)
    end

    # bunq reports each payment in its own currency, which is not necessarily the
    # account's. The entry keeps that currency (the amount is only honest in it) and
    # the pair is recorded here so a later conversion knows what it is looking at.
    # The nested keys follow the SimpleFIN precedent in docs/llm-guides/providers.md.
    def fx_metadata(data, date:)
      currency = payment_currency(data)
      return {} if currency.blank? || currency == account.currency

      {
        "account_currency" => account.currency,
        "fx_from" => currency,
        "fx_amount" => decimal_string(parse_transaction_amount(data)&.abs),
        "fx_date" => date&.iso8601
      }.compact
    end
end
