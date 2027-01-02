# Shared dedup / account-mapping / entry-creation used by TransactionImport and
# bank-statement CSV imports. Keep currency fallback quirks in subclasses via
# effective_row_currency.
module Import::PublishesTransactionRows
  extend ActiveSupport::Concern

  private
    def publish_transaction_rows!(include_tags: false, preserve_existing_metadata: false)
      transaction do
        mappings.each(&:create_mappable!)

        new_transactions = []
        updated_entries = []
        claimed_entry_ids = Set.new

        rows.each_with_index do |row, index|
          mapped_account = account || mappings.accounts.mappable_for(row.account)
          if mapped_account.nil?
            row_number = index + 1
            account_name = row.account.presence || "(blank)"
            error_message = "Row #{row_number}: Account '#{account_name}' is not mapped to an existing account. " \
                           "Please map this account in the import configuration."
            errors.add(:base, error_message)
            raise Import::MappingError, error_message
          end

          category = mappings.categories.mappable_for(row.category)
          tags = if include_tags
            row.tags_list.map { |tag| mappings.tags.mappable_for(tag) }.compact
          else
            []
          end
          effective_currency = effective_row_currency(row, mapped_account)

          adapter = Account::ProviderImportAdapter.new(mapped_account)
          duplicate_entry = adapter.find_duplicate_transaction(
            date: row.date_iso,
            amount: row.signed_amount,
            currency: effective_currency,
            name: row.name,
            exclude_entry_ids: claimed_entry_ids
          )

          if duplicate_entry
            # Keep the entry's original import: reverting this one must not destroy it.
            # Bank imports match on statement descriptions, so filling only blank
            # metadata (and never relocking a foreign entry) leaves the matched
            # transaction exactly as revert will find it.
            if preserve_existing_metadata
              if category.present? && duplicate_entry.transaction.category.blank?
                duplicate_entry.transaction.category = category
              end
              duplicate_entry.notes = row.notes if row.notes.present? && duplicate_entry.notes.blank?
              duplicate_entry.import_locked = true if duplicate_entry.import == self
            else
              duplicate_entry.transaction.category = category if category.present?
              duplicate_entry.notes = row.notes if row.notes.present?
              duplicate_entry.import_locked = true
            end
            duplicate_entry.transaction.tags = tags if tags.any?
            updated_entries << duplicate_entry
            claimed_entry_ids.add(duplicate_entry.id)
          else
            new_transactions << Transaction.new(
              category: category,
              tags: tags,
              entry: Entry.new(
                account: mapped_account,
                date: row.date_iso,
                amount: row.signed_amount,
                name: row.name,
                currency: effective_currency,
                notes: row.notes,
                import: self,
                import_locked: true
              )
            )
          end
        end

        updated_entries.each do |entry|
          entry.transaction.save!
          entry.save!
        end

        Transaction.import!(new_transactions, recursive: true) if new_transactions.any?
      end
    end

    def effective_row_currency(row, mapped_account)
      row.currency.presence || mapped_account.currency.presence || family.currency
    end
end
