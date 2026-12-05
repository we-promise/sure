class PlaidAccount::Liabilities::CreditProcessor
  def initialize(plaid_account)
    @plaid_account = plaid_account
  end

  def process
    return unless credit_data.present?

    import_adapter.update_accountable_attributes(
      attributes: {
        apr: credit_data.dig("aprs", 0, "apr_percentage")
      }.merge(statement_cycle_attributes),
      source: "plaid"
    )

    write_minimum_payment(credit_data.dig("minimum_payment_amount"))
  end

  private
    attr_reader :plaid_account

    # The bank's minimum replaces the stored one, a hand-typed one included, and
    # is recorded as Plaid's, with the statement date it came with, so a
    # percentage minimum gives way to it for that statement only.
    def write_minimum_payment(minimum)
      return if minimum.nil?

      card = account.accountable
      # A refused attribute update above leaves its values and errors on the
      # card; neither is this write's, so the minimum saves on its own.
      card.restore_attributes
      card.errors.clear
      card.enrich_attribute(:minimum_payment, minimum, source: "plaid", ignore_locks: true)
      if card.errors.empty?
        # enrich_attribute records nothing for a value the card already holds,
        # so a minimum that matches Plaid's is recorded as Plaid's here.
        card.data_enrichments.find_or_initialize_by(attribute_name: "minimum_payment", source: "plaid")
          .update!(value: minimum, metadata: { "last_statement_issue_date" => credit_data["last_statement_issue_date"] })
        return
      end

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Plaid card minimum payment refused by the model",
        source: self.class.name,
        provider_key: "plaid",
        account: account,
        account_provider: plaid_account.account_provider,
        metadata: { plaid_account_id: plaid_account.id, minimum_payment: minimum, errors: card.errors.full_messages }
      )
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def account
      plaid_account.current_account
    end

    def credit_data
      plaid_account.raw_liabilities_payload["credit"]
    end

    def statement_cycle_attributes
      {
        statement_close_day: day_of_month(credit_data["last_statement_issue_date"]),
        due_day: day_of_month(credit_data["next_payment_due_date"])
      }.select { |attribute, day| day.present? && account.accountable.public_send(attribute).blank? }
    end

    def day_of_month(raw_date)
      return nil if raw_date.blank?

      Date.parse(raw_date.to_s).day
    rescue Date::Error
      # An unparseable date is no reason to fail a sync over: everything else
      # in the payload is still worth taking.
      nil
    end
end
