# Links already imported transactions to the family's own account whose
# identifier matches the counterparty, once that identifier is known. Only
# the scheme and the last four characters of a counterparty identifier are
# stored on a transaction, so the full identifier is read again from the raw
# rows each Enable Banking account keeps.
class Account::CounterpartyRematcher
  attr_reader :family

  def initialize(family)
    @family = family
  end

  def rematch!
    # Loaded once: the identifier is encrypted, so each record is decrypted.
    @own_accounts = Account.with_account_identifier(family)

    family.enable_banking_items.includes(enable_banking_accounts: :account).find_each do |item|
      item.enable_banking_accounts.each do |enable_banking_account|
        account = enable_banking_account.current_account
        rows = enable_banking_account.raw_transactions_payload.to_a
        next if account.nil? || rows.empty?

        rematch_account!(account, rows)
      end
    end
  end

  private
    def rematch_account!(account, rows)
      own_accounts = @own_accounts.reject { |own_account| own_account.id == account.id }
      external_ids = EnableBankingEntry::Processor.external_ids_for(rows, account: account)

      targets = Hash.new { |hash, key| hash[key] = [] }
      rows.each_with_index do |row, index|
        identification = EnableBankingEntry::Processor.counterparty_account_info(row)[:account]
        next if identification.nil? || external_ids[index].blank?

        currency = row.with_indifferent_access.dig(:transaction_amount, :currency) || account.currency
        own_account_id = Account.own_account_id_matching(own_accounts, identification, currency: currency)
        targets[[ identification[:scheme], identification[:identifier].last(4), own_account_id ]] << external_ids[index]
      end

      # Same rules as the import (Account::ProviderImportAdapter): excluded and
      # import-locked entries are left alone, a user-modified one only gets
      # blank columns filled.
      entries = account.entries.where(source: "enable_banking", entryable_type: "Transaction", excluded: false, import_locked: false)
      now = Time.current

      targets.each do |(scheme, last4, own_account_id), ids|
        attributes = { counterparty_identifier_scheme: scheme, counterparty_identifier_last4: last4, counterparty_own_account_id: own_account_id, updated_at: now }
        matching = entries.where(external_id: ids)
        unmodified = Transaction.where(id: matching.where(user_modified: false).select(:entryable_id))
                                .where("counterparty_own_account_id IS DISTINCT FROM ? OR counterparty_identifier_scheme IS DISTINCT FROM ? OR counterparty_identifier_last4 IS DISTINCT FROM ?", own_account_id, scheme, last4)
        # A non-IBAN identifier never replaces a stored IBAN (see the import).
        unmodified = unmodified.where("counterparty_identifier_scheme IS NULL OR counterparty_identifier_scheme <> 'IBAN'") unless scheme == "IBAN"
        unmodified.update_all(attributes)
        next if own_account_id.nil?

        Transaction.where(id: matching.where(user_modified: true).select(:entryable_id), counterparty_own_account_id: nil)
                   .where("counterparty_identifier_last4 IS NULL OR (counterparty_identifier_scheme = ? AND counterparty_identifier_last4 = ?)", scheme, last4)
                   .update_all(attributes)
      end
    end
end
