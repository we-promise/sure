# Recognises transactions the SimpleFIN bridge re-issued under new ids (#3436).
#
# Some bridges rotate transaction ids for transactions they already served, on a
# live account and on every reconnect. The stored payload is keyed by id, so the
# new row lands beside the old one and both become entries. Deleting either one
# does not hold, because each sync rebuilds entries from the stored payload.
#
# Stored and incoming rows are grouped by content. Within a group, stored rows
# whose id is still served keep it. The rest pair by position with the incoming
# rows whose id is not stored yet: each pair is one transaction under a new id, so
# its entry moves to the new id and the stored row gives way to the incoming one.
# Pairing by position keeps multiplicity: three identical charges map onto three,
# never one. Content-level deduplication would collapse them (#2013, #2720).
#
# Stored rows left unpaired in a group that did receive rows are dropped from the
# payload too. Their twin was served under an id that is already stored, which is
# the duplicate state this defect left behind; the entry stays, but a user who
# deletes it is no longer overruled by the next sync. A group with no incoming
# rows is never touched, so a short or partial response cannot evict history.
#
# Same pairing approach as the Enable Banking importer's rotated-id handling
# (#4159), without its window replacement.
#
# With replaced_account: true the stored rows come from the account being
# replaced, e.g. a reissued card whose new SimpleFIN account repeats recent
# history under new ids. Rows also match on currency, and on memo when they
# have no description or payee. Booked rows pair first, on the full key. A
# transaction still pending on the old card then pairs with a remaining booking
# on the new one by transaction date, amount, description and payee; its entry
# moves only when the sync excluded it as stale and the import includes it again
# on booking. Incoming pending rows are never paired: a booked transaction does
# not turn pending again.
class SimplefinAccount::TransactionIdRotation
  def initialize(stored_rows, incoming_rows, replaced_account: false)
    @stored_rows = stored_rows.to_a
    @incoming_rows = incoming_rows.to_a
    @replaced_account = replaced_account
  end

  # The stored rows to keep, with superseded rows removed.
  def retained_rows
    superseded, _rekeys = pairing
    stored_rows.reject { |row| superseded.include?(row) }
  end

  # Moves each rotated entry to its new id. Run it in the transaction that saves
  # the payload: an entry whose id the payload no longer mentions is duplicated
  # again by the next sync. Returns how many entries moved.
  def rekey_entries!(account)
    return 0 if account.nil?

    entries = account.entries.where(source: "simplefin")
    _superseded, rekeys = replaced_account ? pair(staying: staying_ids(entries)) : pairing
    taken = entries.where(external_id: rekeys.map { |_old_id, new_id| "simplefin_#{new_id}" }).pluck(:external_id).to_set

    rekeys.sum do |old_id, new_id|
      next 0 if taken.include?("simplefin_#{new_id}")

      # One conditional UPDATE, so a concurrent sync cannot re-key the same entry twice.
      entries.where(external_id: "simplefin_#{old_id}").update_all(external_id: "simplefin_#{new_id}", updated_at: Time.current)
    end
  end

  private
    attr_reader :stored_rows, :incoming_rows, :replaced_account

    # Ids of old pending rows whose entry must stay, left out of pairing so they
    # cannot take a booking an eligible twin needs. Loaded in one query.
    def staying_ids(entries)
      pending_ids = stored_rows.filter_map { |row| row_id(row) if SimplefinEntry::Processor.pending?(row) }
      entries.where(external_id: pending_ids.map { |id| "simplefin_#{id}" }).includes(:entryable)
        .reject { |entry| carry?(entry) }.to_set { |entry| entry.external_id.delete_prefix("simplefin_") }
    end

    # A pending entry moves only when the sync excluded it as stale and the import
    # includes it again on booking (Account::ProviderImportAdapter). A visible one
    # could be excluded before its booking arrives and then hide it. Left alone, the
    # booking imports as its own entry and the stale pass excludes the pending one.
    def carry?(entry)
      !entry.entryable.try(:pending?) ||
        (entry.auto_excluded_pending? && (entry.user_modified? || !entry.import_locked?))
    end

    # [stored rows superseded (an identity set), [old_id, new_id] pairs to re-key]
    def pairing
      @pairing ||= pair
    end

    def pair(staying: Set.new)
      superseded = Set.new.compare_by_identity
      paired = Set.new.compare_by_identity
      rekeys = []

      stored_ids = stored_rows.filter_map { |row| row_id(row) }.to_set
      incoming_ids = incoming_rows.filter_map { |row| row_id(row) }.to_set
      pairable_rows = with_ids(incoming_rows)
      pairable_rows = pairable_rows.reject { |row| SimplefinEntry::Processor.pending?(row) } if replaced_account
      candidates = with_ids(stored_rows).reject { |row| staying.include?(row_id(row)) }

      passes = [ [ candidates, method(:content_key) ] ]
      passes << [ candidates.select { |row| SimplefinEntry::Processor.pending?(row) }, method(:pending_key) ] if replaced_account

      passes.each do |old_candidates, key_for|
        incoming_by_content = pairable_rows.reject { |row| paired.include?(row) }.group_by(&key_for)

        old_candidates.reject { |row| superseded.include?(row) }.group_by(&key_for).each do |key, old_rows|
          next if key.nil?
          new_rows = incoming_by_content[key] or next

          unserved = old_rows.reject { |row| incoming_ids.include?(row_id(row)) }
          unstored = new_rows.reject { |row| stored_ids.include?(row_id(row)) }

          unserved.each_with_index do |old_row, index|
            superseded << old_row
            next unless unstored[index]

            paired << unstored[index]
            rekeys << [ row_id(old_row), row_id(unstored[index]) ]
          end
        end
      end

      [ superseded, rekeys ]
    end

    # SimplefinEntry::Processor cannot import a row without an id, so only rows
    # with one can be paired.
    def with_ids(rows)
      rows.select { |row| row_id(row) }
    end

    def row_id(row)
      row.with_indifferent_access[:id].presence&.to_s
    end

    def content_key(row)
      t = row.with_indifferent_access
      key = [
        epoch(t[:posted]),
        epoch(t[:transacted_at]),
        t[:amount].to_d,
        t[:description].to_s,
        t[:payee].to_s,
        SimplefinEntry::Processor.pending?(t)
      ]
      replaced_account ? key + account_key(t) : key
    end

    # An old pending row and its booking share the transaction date, not the posted one.
    def pending_key(row)
      t = row.with_indifferent_access
      transacted_at = epoch(t[:transacted_at]) or return
      [ transacted_at, t[:amount].to_d, t[:description].to_s, t[:payee].to_s ] + account_key(t)
    end

    # Two accounts' feeds can differ in currency, and invoices may differ only in memo.
    def account_key(t)
      [ t[:currency], (t[:memo].to_s if t[:description].blank? && t[:payee].blank?) ]
    end

    # Bridges send epoch seconds or ISO strings (see Simplefin::DateUtils).
    # String#to_i would read every ISO date in a year as that year, so two
    # charges months apart would share a content group.
    def epoch(value)
      Simplefin::DateUtils.parse_provider_time(value)&.to_i
    end
end
