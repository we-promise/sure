# Repairs what the first MoneyMoney import left behind in a live database.
#
# The import matched accounts by name, and MoneyMoney names two of them
# differently from bunq (`Savings` vs `Sparkonto`, `Finanzen` vs `Finanzen
# Versicherungen`), so it created disabled twins that hold thousands of
# bookings while the bank-synced accounts look almost empty. On top of that the
# same bookings arrived twice: once from bunq, once from the file.
#
# Nothing here runs on a whim: every run is a dry run unless `apply:` is true,
# the keeper of a merge is always the bank-linked account (never the imported
# twin), a booking is only moved onto the keeper where that keeper has no entry
# with the same date, amount and name, and a merged account is disabled rather
# than deleted. Deleting one takes `destroy:` on top of `apply:` and only ever
# touches an account this import created whose bookings are all gone.
class MoneyMoneyImport::DuplicateRepair
  # Rows the MoneyMoney import created. Before this version existed the import
  # set no source at all, so a nil source with an import_id is one of its rows.
  IMPORTED_SOURCES = [ nil, MoneyMoneyImport::ENTRY_SOURCE ].freeze

  # A bank sync owns its rows; anything else that is not the import came from
  # another provider or a manual entry, which a merge must not delete.
  PROVIDER_SOURCES_EXCLUDED = IMPORTED_SOURCES

  Result = Struct.new(:pairs, :moved, :duplicates, :collapsed, :disabled, :already_disabled,
                      :destroyed, :skipped, :backfilled, :tagged, :untagged_ambiguous, :warnings,
                      keyword_init: true) do
    def changed?
      moved.positive? || duplicates.positive? || collapsed.positive? || disabled.positive? ||
        destroyed.positive? || backfilled.positive? || tagged.positive?
    end
  end

  def initialize(family: nil, apply: false, destroy: false)
    @family = family
    @apply = apply
    @destroy = destroy
  end

  def call
    result = Result.new(pairs: [], moved: 0, duplicates: 0, collapsed: 0,
                        disabled: 0, already_disabled: 0, destroyed: 0, skipped: 0,
                        backfilled: 0, tagged: 0, untagged_ambiguous: 0, warnings: [])
    backfill_provenance(result)
    tag_ambiguous_matches(result)
    merge_duplicate_accounts(result)
    collapse_imported_twins(result)
    result
  end

  def self.report(result, applied:)
    lines = []
    lines << (applied ? "APPLIED" : "DRY RUN — nothing was written")
    lines << ""
    lines << "Rows given a source marker: #{result.backfilled}"
    lines << "Ambiguous bookings tagged for review: #{result.tagged} " \
             "(#{result.untagged_ambiguous} reported rows could not be matched to a row; see warnings)"
    lines << ""
    lines << "Duplicate account pairs: #{result.pairs.size}"
    result.pairs.each do |pair|
      lines << "  #{pair[:iban]}: keep #{pair[:keeper]} ← merge #{pair[:loser]}"
      lines << "    moved #{pair[:moved]}, duplicate copies removed #{pair[:duplicates]}"
    end
    lines << ""
    lines << "Bookings moved onto the keeper: #{result.moved}"
    lines << "Duplicate copies on the twin removed: #{result.duplicates}"
    lines << "Imported twins of a bank booking removed: #{result.collapsed}"
    lines << "Accounts disabled: #{result.disabled}"
    lines << "Accounts that were already disabled: #{result.already_disabled}"
    lines << "Accounts destroyed: #{result.destroyed}"
    lines << "Skipped (left alone, see warnings): #{result.skipped}"

    unless result.warnings.empty?
      lines << ""
      lines << "Warnings:"
      result.warnings.each { |warning| lines << "  - #{warning}" }
    end
    lines.join("\n")
  end

  private
    attr_reader :family, :apply, :destroy

    def apply?
      apply
    end

    def accounts
      scope = Account.order(:name)
      family ? scope.where(family_id: family.id) : scope
    end

    # Two accounts are the same one when their IBAN is: the bank keeps it as the
    # provider account number, and an account an earlier import created only
    # kept it in the notes.
    def merge_duplicate_accounts(result)
      groups = accounts.to_a.filter_map do |account|
        iban = iban_for(account)
        next if iban.blank?

        [ account.family_id, iban, account ]
      end.group_by { |family_id, iban, _account| [ family_id, iban ] }

      groups.each do |(_family_id, iban), rows|
        candidates = rows.map(&:last)
        next if candidates.size < 2

        keepers = candidates.select { |account| provider_linked?(account) && account.import_id.nil? }
        losers = candidates.reject { |account| keepers.include?(account) }

        unless keepers.one?
          result.warnings << "#{iban}: #{candidates.map(&:name).to_sentence} share an IBAN but " \
                             "#{keepers.empty? ? 'none' : 'more than one'} is bank-linked; left alone"
          result.skipped += candidates.size
          next
        end

        keeper = keepers.first
        losers.each do |loser|
          if loser.import_id.nil?
            result.warnings << "#{iban}: #{loser.name} shares the IBAN but was not created by an " \
                               "import; left alone"
            result.skipped += 1
            next
          end

          pair = { iban: iban, keeper: keeper.name, loser: loser.name, moved: 0, duplicates: 0 }
          merge_entries(keeper, loser, pair)
          result.moved += pair[:moved]
          result.duplicates += pair[:duplicates]
          result.pairs << pair
          retire(loser, result)
        end
      end
    end

    def merge_entries(keeper, loser, pair)
      loser.entries.order(:date, :id).each do |entry|
        # A booking the keeper already has is the same booking, delivered twice:
        # moving it would duplicate it, leaving it would strand it on an account
        # that is about to disappear, so the loser's copy goes.
        if keeper_has_entry?(keeper, entry)
          entry.destroy! if apply?
          pair[:duplicates] += 1
          next
        end

        entry.update!(account: keeper) if apply?
        pair[:moved] += 1
      end

      refresh_balance(keeper) if apply?
    end

    def keeper_has_entry?(keeper, entry)
      return false if entry.parent_entry_id.present?

      keeper.entries.exists?(
        entryable_type: entry.entryable_type, date: entry.date,
        amount: entry.amount, name: entry.name
      )
    end

    # A merge is not reversible once the loser is gone, so the account is only
    # disabled here. Deleting it needs a second, explicit decision.
    def retire(loser, result)
      if destroy && loser.entries.none?
        loser.destroy! if apply?
        result.destroyed += 1
        return
      end

      # The analysed database's twins are already disabled; saying "disabled: 2"
      # there would be a lie about what the run did.
      if loser.disabled?
        result.already_disabled += 1
        return
      end

      # Through the state machine, so disabled_at is stamped like any other
      # disabled account. A status the machine cannot leave is left alone.
      return unless loser.may_disable?

      loser.disable! if apply?
      result.disabled += 1
    end

    # The bank already delivered these bookings. The imported copy is the twin,
    # so it goes — but only where exactly one bank entry has the same account,
    # day, amount and name, and only for rows the import created.
    def collapse_imported_twins(result)
      scope = Entry.where(entryable_type: "Transaction", parent_entry_id: nil)
                   .where(source: IMPORTED_SOURCES)
                   .where.not(import_id: nil)
      scope = scope.where(account_id: accounts.select(:id)) if family

      scope.find_each do |imported|
        twins = Entry.where(
          account_id: imported.account_id, entryable_type: "Transaction",
          parent_entry_id: nil, date: imported.date, amount: imported.amount, name: imported.name
        ).where.not(source: PROVIDER_SOURCES_EXCLUDED)

        next unless twins.one?

        imported.destroy! if apply?
        result.collapsed += 1
      end
    end

    # The first import wrote rows without a source marker, which is why "did a
    # bank or a file write this?" was unanswerable. The import_id is there, so
    # the marker is a one-line backfill rather than a guess.
    def backfill_provenance(result)
      scope = Entry.where(source: IMPORTED_SOURCES).where.not(import_id: nil)
      scope = scope.where(account_id: accounts.select(:id)) if family

      result.backfilled = scope.count
      scope.update_all(source: MoneyMoneyImport::ENTRY_SOURCE) if apply?
    end

    # The rows an import already refused to guess between are long imported; no
    # tag was written for them because the tag only exists from this version on.
    # They are re-created here from the import's own report, which names the
    # account, day, amount and payee of every one, so the tag link in the UI
    # finally has something to show.
    def tag_ambiguous_matches(result)
      imports.each do |import|
        reported = Array(import.summary["ambiguous_matches"])
        reported.each do |match|
          entry = ambiguous_entry_for(import, match)
          if entry.nil? || entry.entryable_type != "Transaction"
            result.untagged_ambiguous += 1
            result.warnings << "#{import.id}: no row for the ambiguous booking " \
                              "#{match['date']} #{match['amount']} #{match['name']}; " \
                              "it may have been merged or deleted already"
            next
          end

          tag = ambiguous_tag_for(import)
          next if tag && entry.entryable.taggings.exists?(tag_id: tag.id)

          tag_ambiguous_entry(entry, match, import) if apply?
          result.tagged += 1
        end
      end
    end

    def ambiguous_entry_for(import, match)
      account = import.family.accounts.find_by(name: match["account"])
      return if account.nil? || match["date"].blank? || match["amount"].blank?

      account.entries
        .where(entryable_type: "Transaction", parent_entry_id: nil, import_id: import.id)
        .where(date: match["date"], amount: BigDecimal(match["amount"].to_s), name: match["name"])
        .order(:id)
        .first
    end

    def tag_ambiguous_entry(entry, match, import)
      transaction = entry.entryable
      transaction.taggings.find_or_create_by!(tag: ambiguous_tag_for(import))
      transaction.update!(extra: transaction.extra.to_h.deep_merge(
        "import_match_failure" => {
          "import_id" => entry.import_id,
          "candidates" => Array(match["candidates"])
        }
      ))
    end

    # One tag per import, with the same name the importer writes, so the link on
    # the success page and a freshly imported batch share it. A dry run must not
    # create the tag row either, so the name is only looked up until the run is
    # allowed to write.
    def ambiguous_tag_for(import)
      name = "#{Family::DataImporter::AMBIGUOUS_TAG_PREFIX}#{import.id}"
      existing = import.family.tags.find_by(name: name)
      return existing if existing || !apply?

      import.family.tags.create!(name: name, color: Tag::COLORS.first)
    end

    def imports
      scope = MoneyMoneyImport.order(:created_at)
      family ? scope.where(family_id: family.id) : scope
    end

    def iban_for(account)
      iban_from_provider(account) || iban_from_notes(account.notes)
    end

    def iban_from_provider(account)
      number = account.account_providers.includes(:provider).filter_map do |link|
        link.provider.account_number if link.provider.respond_to?(:account_number)
      end.first
      Import::MoneyMoneyAccountMapping.normalize_iban(number)
    end

    def iban_from_notes(notes)
      match = notes.to_s.match(/IBAN\s+([A-Za-z]{2}[0-9A-Za-z ]{13,32})/)
      Import::MoneyMoneyAccountMapping.normalize_iban(match && match[1])
    end

    def provider_linked?(account)
      account.account_providers.any?
    end

    # `accounts.balance` is a cache of the account's current value; after moving
    # entries onto the keeper it has to say what they add up to.
    def refresh_balance(account)
      balance = account.entries.excluding_split_parents.sum(:amount).to_d
      account.update_columns(balance: balance, cash_balance: balance)
    end
end
