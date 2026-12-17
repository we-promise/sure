# frozen_string_literal: true

module Onchain
  # A mainnet Shelley address (addr1…) or reward address (stake1…), decoded and
  # checksum-verified. Byron addresses and testnets are refused.
  #
  # A Cardano wallet is an HD wallet whose addresses share one stake key, and the
  # stake address is what identifies the wallet: its balance covers every address
  # carrying that key, plus unclaimed rewards. So a base address resolves to its
  # stake address, and only addresses with no stake part (enterprise, pointer)
  # are read on their own.
  class CardanoAddress
    # Shelley addresses exceed bech32's usual 90-character cap; CIP-19 has none.
    MAX_LENGTH = 130
    MAINNET = 1
    # Header high nibble (CIP-19).
    BASE_TYPES = (0..3)
    POINTER_TYPES = (4..5)
    ENTERPRISE_TYPES = (6..7)
    STAKE_TYPES = (14..15)
    # A key or script hash is 28 bytes; the header is one more.
    HASH_SIZE = 28

    def self.parse(value)
      new(value)
    rescue ArgumentError
      nil
    end

    attr_reader :bytes

    def initialize(value)
      text = value.to_s.strip
      hrp, data, encoding = Bech32.decode(text, MAX_LENGTH)
      raise ArgumentError, "Invalid Cardano address" unless encoding == Bech32::Encoding::BECH32

      payload = Bech32.convert_bits(data, 5, 8, false)
      raise ArgumentError, "Invalid Cardano address" if payload.blank?

      @hrp = hrp
      @bytes = payload
      raise ArgumentError, "Invalid Cardano address" unless well_formed?
    end

    def stake?
      STAKE_TYPES.cover?(type)
    end

    # The address balances are read from: the stake address for anything that
    # carries a stake key, the address itself otherwise.
    def account_address
      return to_s if stake?
      return to_s unless BASE_TYPES.cover?(type)

      # Bit 5 of a base header says the stake credential is a script hash; the
      # reward address keeps that distinction in its own header (0xe1 / 0xf1).
      stake_header = ((type & 0b10).zero? ? 0xe0 : 0xf0) | MAINNET
      self.class.encode("stake", [ stake_header ] + bytes[(1 + HASH_SIZE)..])
    end

    def to_s
      self.class.encode(@hrp, bytes)
    end

    def self.encode(hrp, bytes)
      Bech32.encode(hrp, Bech32.convert_bits(bytes, 8, 5, true), Bech32::Encoding::BECH32)
    end

    private
      def type
        bytes.first >> 4
      end

      def network
        bytes.first & 0x0f
      end

      # Exactly three variable-length integers (slot, transaction index,
      # certificate index): the high bit of a byte asks for another one.
      def pointer?(pointer_bytes)
        remaining = pointer_bytes.dup
        3.times do
          return false if remaining.empty?

          remaining.shift while remaining.first >= 0x80 && remaining.size > 1
          return false if remaining.first >= 0x80

          remaining.shift
        end
        remaining.empty?
      end

      def well_formed?
        return false unless network == MAINNET

        case type
        when BASE_TYPES then @hrp == "addr" && bytes.size == 1 + 2 * HASH_SIZE
        when ENTERPRISE_TYPES then @hrp == "addr" && bytes.size == 1 + HASH_SIZE
        when POINTER_TYPES then @hrp == "addr" && bytes.size > 1 + HASH_SIZE && pointer?(bytes[(1 + HASH_SIZE)..])
        when STAKE_TYPES then @hrp == "stake" && bytes.size == 1 + HASH_SIZE
        else false
        end
      end
  end
end
