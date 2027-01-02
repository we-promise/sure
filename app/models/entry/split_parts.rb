# frozen_string_literal: true

# Parses the parts of a manual split request into the rows Entry#split_once! and
# Entry#resplit! take. Shared by Api::V1::SplitsController and the assistant's
# split_transaction tool so the amount limits and reference checks can't drift.
#
# The two callers differ in what a caller sends, so those differences are options:
#
# - magnitudes: false (REST) takes amounts in the entry's own sign convention, as
#   GET /api/v1/transactions returns them. true (assistant) takes positive
#   magnitudes, as get_transactions returns them, and gives each part the
#   parent's direction.
# - exact: false (REST) rounds to the column's scale. true (assistant) rejects
#   extra decimals, so the sum check runs on what the caller sent.
# - strict_booleans: true (assistant) only accepts a JSON boolean for excluded;
#   MCP passes arguments through untyped, and "true" would be stored as
#   included. false (REST) leaves casting to the model, as before.
#
# Raises Entry::SplitParts::Invalid on the first bad part. Its #code says what
# was wrong, #position which part (1-based), and #kind/#id the unknown reference.
class Entry::SplitParts
  # entries.amount is decimal(19,4). Children are rounded independently on
  # assignment, so raw values that sum to the parent can persist as a total
  # that does not: 33.33335 + 66.66665 becomes 33.3334 + 66.6667 = 100.0001.
  AMOUNT_SCALE = 4
  # 15 integer digits. Oversized amounts that cancel out pass split!'s sum
  # check and then overflow the column, which surfaces as a 500.
  AMOUNT_LIMIT = BigDecimal(10)**15

  class Invalid < StandardError
    attr_reader :code, :position, :kind, :id

    def initialize(code, message, position: nil, kind: nil, id: nil)
      @code = code
      @position = position
      @kind = kind
      @id = id
      super(message)
    end
  end

  def self.parse(raw, entry:, references:, magnitudes: false, exact: false, strict_booleans: false)
    new(entry:, references:, magnitudes:, exact:, strict_booleans:).parse(raw)
  end

  def initialize(entry:, references:, magnitudes:, exact:, strict_booleans:)
    @entry = entry
    @references = references
    @magnitudes = magnitudes
    @exact = exact
    @strict_booleans = strict_booleans
  end

  def parse(raw)
    raise Invalid.new(:invalid_splits, "splits must be a non-empty array") unless raw.is_a?(Array) && raw.any?

    raw.each_with_index.map { |part, index| parse_part(part, index + 1) }
  end

  private
    attr_reader :entry, :references

    def parse_part(part, position)
      part = attributes(part)
      raise Invalid.new(:invalid_splits, "each split must be an object", position:) unless part

      unless part[:tag_ids].nil? || (part[:tag_ids].is_a?(Array) && part[:tag_ids].all?(String))
        raise Invalid.new(:invalid_reference, "tag_ids must be an array of tag ids", position:)
      end
      # A non-scalar id would otherwise be dropped and the child stored without it.
      %i[id category_id merchant_id].each do |key|
        next if part[key].nil? || part[key].is_a?(String)

        raise Invalid.new(:invalid_reference, "#{key} must be an id", position:)
      end

      ids = { category_id: part[:category_id], merchant_id: part[:merchant_id], tag_ids: part[:tag_ids] }
      kind, id = references.unknown(**ids).first
      raise Invalid.new(:unknown_reference, "Unknown #{kind}: #{id}", position:, kind:, id:) if kind

      {
        id: part[:id],
        name: parse_name(part[:name]),
        amount: parse_amount(part[:amount], position),
        notes: parse_notes(part[:notes], position),
        excluded: parse_excluded(part, position),
        # Nothing is dropped here (unknown ids were rejected above); scope only
        # normalizes. Without a merchant_id the child keeps the parent's merchant.
        **references.scope(**ids)
      }
    end

    # Only the keys read below are used, so unpermitted request params are safe
    # to read here; the type checks stand in for permit, which would silently
    # drop a non-scalar id.
    def attributes(part)
      if part.respond_to?(:to_unsafe_h)
        part.to_unsafe_h
      elsif part.is_a?(Hash)
        part.with_indifferent_access
      end
    end

    # Optional, defaulting to the parent's name; Entry validates presence. A
    # non-string is treated as missing rather than stored as "[]" or "123".
    def parse_name(value)
      return entry.name unless value.is_a?(String)

      value.strip.presence || entry.name
    end

    def parse_notes(value, position)
      return nil if value.nil?
      raise Invalid.new(:invalid_notes, "notes must be a string", position:) unless value.is_a?(String)

      value.presence
    end

    def parse_amount(value, position)
      amount = decimal(value)
      raise Invalid.new(:invalid_amount, "each split requires a numeric amount", position:) if amount.nil?

      if @magnitudes
        raise Invalid.new(:invalid_amount, "split amount must be positive", position:) unless amount.positive?

        amount = -amount if entry.amount.negative?
      end

      rounded = amount.round(AMOUNT_SCALE)
      if @exact && rounded != amount
        raise Invalid.new(:invalid_amount, "split amount has more than #{AMOUNT_SCALE} decimal places", position:)
      end

      # Checked after rounding: 999999999999999.99995 is under the limit as
      # sent and at it once rounded.
      raise Invalid.new(:amount_out_of_range, "split amount is out of range", position:) unless rounded.abs < AMOUNT_LIMIT

      rounded
    end

    def decimal(value)
      return nil unless value.is_a?(String) || value.is_a?(Numeric)

      amount = BigDecimal(value.to_s.strip, exception: false)
      amount if amount&.finite?
    rescue ArgumentError, TypeError
      nil
    end

    def parse_excluded(part, position)
      value = part[:excluded]

      if @strict_booleans
        # Only an absent key defaults; an explicit null is not a boolean.
        return false unless part.key?(:excluded)
        return value if value == true || value == false

        raise Invalid.new(:invalid_excluded, "excluded must be true or false", position:)
      end

      # Left to the model's boolean cast, as permitted params were before; a
      # non-scalar is dropped, as permit dropped it.
      value unless value.is_a?(Array) || value.is_a?(Hash)
    end
end
