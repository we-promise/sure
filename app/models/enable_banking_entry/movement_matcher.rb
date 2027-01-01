# Pairs stored raw rows with newly fetched ones when they share the same content
# (date, amount, parties, remittance) but no identifier, so only the remaining
# fields can tell which row is which.
module EnableBankingEntry::MovementMatcher
  # Scoring every pair is quadratic, so larger groups skip it.
  MAX_SCORED_PAIRS = 2_500

  # Left out of the comparison: they change when a movement books or is re-issued.
  NON_MOVEMENT_FIELDS = %i[transaction_id entry_reference _content_occurrence _pending status].freeze

  class << self
    # Pairs the closest rows first (fewest differing fields), then booked before
    # pending, in occurrence and stored order. Each row is used at most once.
    #
    # @return [Array<Array(Hash, Hash)>] the given row objects, as [ stored, fetched ]
    def pairs(stored_rows, fetched_rows)
      return large_group_pairs(stored_rows, fetched_rows) if stored_rows.size * fetched_rows.size > MAX_SCORED_PAIRS

      # Identical rows have nothing but their order to go by, so their new
      # identifiers are ordered canonically: the response order can change.
      if stored_rows.all? { |row| row.with_indifferent_access[:_content_occurrence].present? }
        fetched_rows = fetched_rows.sort_by { |row| stable_row_key(row) }
      end

      candidates = stored_rows.each_with_index.to_a.product(fetched_rows.each_with_index.to_a)
      candidates.sort_by! do |(stored, stored_index), (fetched, fetched_index)|
        [ differing_field_count(stored, fetched), *stored_order(stored), stored_index, fetched_index ]
      end

      paired = Set.new.compare_by_identity
      candidates.filter_map do |(stored, _), (fetched, _)|
        next if paired.include?(stored) || paired.include?(fetched)

        paired << stored << fetched
        [ stored, fetched ]
      end
    end

    # True when nothing but identifiers and booking status tells the rows apart.
    def same_movement?(row, other)
      movement_fields(row) == movement_fields(other)
    end

    # The complete provider row in a canonical order, to sort otherwise identical
    # content the same way whatever order the bank returns it in.
    def stable_row_key(row)
      canonical_value(row.with_indifferent_access.except(:_content_occurrence)).to_json
    end

    private

      # Pairs unchanged movements first and the rest in stored order with the
      # fetched rows in canonical order, so the response order does not matter.
      def large_group_pairs(stored_rows, fetched_rows)
        available = fetched_rows.sort_by { |row| stable_row_key(row) }.group_by { |row| movement_fields(row) }
        ordered = stored_rows.sort_by.with_index { |row, index| [ *stored_order(row), index ] }
        identical, changed = ordered.map { |row| [ row, available[movement_fields(row)]&.shift ] }.partition(&:last)
        identical + changed.map(&:first).zip(available.values.flatten(1)).select(&:last)
      end

      def differing_field_count(stored_row, fetched_row)
        stored, fetched = movement_fields(stored_row), movement_fields(fetched_row)
        (stored.keys | fetched.keys).count { |key| stored[key] != fetched[key] }
      end

      def movement_fields(row)
        canonical_value(row.with_indifferent_access.except(*NON_MOVEMENT_FIELDS))
      end

      def stored_order(row)
        [ EnableBankingEntry::Processor.pending_payload?(row) ? 1 : 0, row.with_indifferent_access[:_content_occurrence].to_i ]
      end

      def canonical_value(value)
        case value
        when Hash
          value.keys.sort_by(&:to_s).to_h { |key| [ key.to_s, canonical_value(value[key]) ] }
        when Array
          value.map { |item| canonical_value(item) }
        else
          value
        end
      end
  end
end
