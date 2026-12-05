# The Mercury processor used to join the transaction's `details` into the
# entry's note. Mercury sends `details` as an object, so the note got its
# Ruby inspect text, e.g. `{"debitCardInfo" => {"id" => "..."}}`, or the
# routing and account numbers of an ACH or wire. The processor no longer does
# this, but a resync leaves those notes in place: notes are only written when
# the new value is present, and rows outside the sync window are never
# processed again.
#
# Only a note that is exactly such a hash, or ends in " - " followed by one,
# is changed. The match is keyed on Mercury's `details` keys and accepts both
# `Hash#inspect` formats (`{"k"=>"v"}` before Ruby 3.4, `{"k" => "v"}` after).
# Only the last such hash is stripped, so a memo that itself ends in a hash
# keeps it, and the note becomes NULL when nothing is left.
# Any other text is left alone, and so is a note the user edited (its notes
# attribute is locked), which makes the migration safe to run more than once.
# Each update re-checks the note and the lock, so an edit saved while the
# migration runs is kept.
class StripMercuryDetailsFromEntryNotes < ActiveRecord::Migration[8.1]
  DETAILS_KEYS = %w[
    debitCardInfo
    electronicRoutingInfo
    domesticWireRoutingInfo
    internationalWireRoutingInfo
    address
  ].freeze

  DETAILS_NOTE = /\A(?:(?<memo>.*) - )?\{"(?:#{DETAILS_KEYS.join("|")})" ?=>.*\}\z/m

  def up
    clean(candidate_rows)
  end

  # The removed text exposed banking details and is not put back.
  def down
    raise ActiveRecord::IrreversibleMigration
  end

  private
    def candidate_rows
      select_rows(<<~'SQL')
        SELECT id, notes FROM entries
        WHERE source = 'mercury'
          AND external_id LIKE 'mercury\_%'
          AND notes LIKE '%{"%=>%}'
          AND NOT (COALESCE(locked_attributes, '{}'::jsonb) ? 'notes')
      SQL
    end

    def clean(rows)
      cleaned = 0
      rows.each do |id, notes|
        match = DETAILS_NOTE.match(notes)
        next unless match

        cleaned += exec_update(<<~SQL)
          UPDATE entries
          SET notes = #{connection.quote(match[:memo].presence)}, updated_at = CURRENT_TIMESTAMP
          WHERE id = #{connection.quote(id)}
            AND notes = #{connection.quote(notes)}
            AND NOT (COALESCE(locked_attributes, '{}'::jsonb) ? 'notes')
        SQL
      end

      say "Removed Mercury transaction details from #{cleaned} entry notes"
    end
end
