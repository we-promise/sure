# frozen_string_literal: true

class BunqAccount::Transactions::Processor
  include BunqAccount::DataHelpers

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
      name = entry_name(data)

      Rails.logger.info "BunqAccount::Transactions::Processor - Importing transaction: id=#{external_id} amount=#{amount} date=#{date}"

      # `replace_extra_namespaces` makes the bunq namespace a snapshot of what this
      # sync reported, so a field bunq stops sending does not linger on the entry.
      import_adapter.import_transaction(
        external_id: external_id,
        amount: amount,
        currency: currency,
        date: date,
        name: name[0..254], # Limit to 255 chars
        source: "bunq",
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

    # bunq puts the readable text in `description`; the counterparty name is the
    # fallback for the payments that carry an empty description.
    def entry_name(data)
      data[:description].presence ||
        counterparty(data)[:display_name].presence ||
        counterparty(data)[:name].presence ||
        "Transaction"
    end

    def build_extra_metadata(data, date:)
      {
        "bunq" => {
          "id" => data[:id],
          "type" => data[:type],
          "sub_type" => data[:sub_type],
          "payment_type" => data[:payment_type],
          "description" => data[:description],
          "merchant_reference" => data[:merchant_reference],
          "counterparty_name" => counterparty(data)[:display_name],
          "counterparty_iban" => counterparty(data)[:iban],
          "balance_after_mutation" => balance_after_mutation(data)
        }.merge(fx_metadata(data, date: date)).compact
      }
    end

    def counterparty(data)
      @counterparties ||= {}
      @counterparties[data[:id]] ||= (data[:counterparty_alias].is_a?(Hash) ? data[:counterparty_alias] : {})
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
        "fx_amount" => parse_transaction_amount(data)&.abs&.to_s,
        "fx_date" => date&.iso8601
      }.compact
    end
end
