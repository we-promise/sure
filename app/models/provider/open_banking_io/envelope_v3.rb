# frozen_string_literal: true

# The post-quantum envelope: HPKE base mode with X-Wing (ML-KEM-768 and X25519), HKDF-SHA256 and AES-256-GCM.
# version (0x03) | key id (8) | ML-KEM ciphertext (1088) | X25519 public key (32) | ciphertext | tag (16)
class Provider::OpenBankingIo::EnvelopeV3
  VERSION = 3
  TYPES = { account: 1, display_name: 2, balance: 3, transaction: 4, uid: 5, session_id: 6, key_challenge: 7, upcoming_transaction: 8 }.freeze

  TRANSACTION_FIELDS = %w[
    amount currency creditDebitIndicator status bankTransactionCode creditorName creditorIban creditorBban creditorAgentBic
    creditorEmail creditorPhone debtorName debtorIban debtorBban debtorAgentBic debtorEmail debtorPhone debtorCardIssuer
    debtorCardLast4 remittanceInformation note referenceNumber referenceNumberSchema entryReference exchangeRate
    instructedAmount instructedCurrency merchantCategoryCode balanceAfter balanceAfterCurrency balanceAfterComputed rawJson user
  ].freeze
  FIELDS = {
    account: %w[ownerName iban bban accountName product usage description user],
    display_name: %w[displayName user],
    balance: %w[amount currency balanceType name user],
    transaction: TRANSACTION_FIELDS,
    uid: %w[uid user],
    session_id: %w[sessionId user],
    key_challenge: %w[nonce probe],
    upcoming_transaction: TRANSACTION_FIELDS
  }.freeze
  # A row must have these, so that none is read from a column outside the envelope.
  REQUIRED = %w[amount currency creditDebitIndicator balanceType uid sessionId].freeze
  SIZE = /\A[0-9]+(\.[0-9]+)?\z/
  SIGNED_AMOUNT = /\A-?[0-9]+(\.[0-9]+)?\z/

  KEY_FORMAT = /\Aobv3_sk_([A-Za-z0-9_-]{48})\z/
  LAYOUT = "a9a1088a32a*"
  TAG_LENGTH = 16
  BLOCK_LENGTH = 256
  # What comes before the 64 seed bytes in a PKCS#8 ML-KEM-768 private key, the form OpenSSL reads.
  ML_KEM_PKCS8_PREFIX = [ "3054020100300b060960864801650304040204428040" ].pack("H*").freeze
  XWING_LABEL = "\\.//^\\".b.freeze
  INFO = "open-banking.io/envelope/v3".b.freeze
  HPKE_SUITE = "HPKE\x64\x7a\x00\x01\x00\x02".b.freeze
  NO_SCOPE = ("\0" * 16).b.freeze
  UUID = /\A\h{8}-?\h{4}-?\h{4}-?\h{4}-?\h{12}\z/

  # The fields listed for the type. A partner's key opens the rows of all its customers, so a reader
  # that knows its user refuses a row that names another.
  def self.listed_fields(type, plaintext, user: nil)
    text = plaintext.dup.force_encoding(Encoding::UTF_8)
    content = JSON.parse(text, allow_comments: false) if text.valid_encoding?
    raise ArgumentError unless content.is_a?(Hash)

    listed = FIELDS.fetch(type)
    fields = content.slice(*listed).compact
    raise ArgumentError unless fields.values.all?(String) && (listed & REQUIRED).none? { |name| fields[name].to_s.empty? }
    raise ArgumentError if user.present? && listed.include?("user") && fields["user"] != user

    # A transaction's amount is a size, and its direction gives the sign.
    transaction = listed.include?("creditDebitIndicator")
    raise ArgumentError if transaction && %w[CRDT DBIT].exclude?(fields["creditDebitIndicator"])
    raise ArgumentError unless fields.slice("amount").values.all?(transaction ? SIZE : SIGNED_AMOUNT) && fields.slice("balanceAfter").values.all?(SIGNED_AMOUNT)

    fields
  end

  # The key is "obv3_sk_" and a 32-byte seed with 4 bytes of its SHA-256, in base64url.
  def initialize(key, user: nil)
    seed, checksum = Base64.urlsafe_decode64(key.to_s[KEY_FORMAT, 1].to_s).unpack("a32a4")
    raise ArgumentError unless checksum == OpenSSL::Digest.digest("SHA256", seed).byteslice(0, 4)

    @user = user
    ml_kem_seed, x25519_key = OpenSSL::Digest.new("SHAKE256").update(seed).squeeze(96).unpack("a64a32")
    # The empty passphrase keeps OpenSSL from prompting for one on the terminal.
    @ml_kem = OpenSSL::PKey.read(ML_KEM_PKCS8_PREFIX + ml_kem_seed, "")
    @x25519 = OpenSSL::PKey.new_raw_private_key("X25519", x25519_key)
    @header = [ VERSION ].pack("C") + OpenSSL::Digest.digest("SHA256", @ml_kem.raw_public_key + @x25519.raw_public_key).byteslice(0, 8)
  # Before OpenSSL 3.3 Digest#squeeze raises NotImplementedError.
  rescue OpenSSL::OpenSSLError, NotImplementedError
    raise Provider::OpenBankingIo::Error.new("open-banking.io's post-quantum key needs OpenSSL 3.5 or newer", :unsupported)
  end

  # The scope is the id of the account the envelope belongs to.
  def open(type, scope, bytes)
    header, ciphertext, ephemeral, sealed = bytes.unpack(LAYOUT)
    padded_length = sealed.bytesize - TAG_LENGTH
    raise ArgumentError unless padded_length.positive? && (padded_length % BLOCK_LENGTH).zero?
    raise ArgumentError unless header == @header && FIELDS.key?(type)

    # Never stored: a row moved to another account or field does not open.
    info = INFO + @header + [ TYPES.fetch(type) ].pack("C") + scope_bytes(type, scope)
    key, nonce = key_schedule(decapsulate(ciphertext, ephemeral), info)
    self.class.listed_fields(type, unpad(decrypt(key, nonce, sealed)), user: @user)
  end

  private

    def scope_bytes(type, scope)
      raise ArgumentError unless UUID.match?(scope.to_s)

      bytes = [ scope.to_s.delete("-") ].pack("H*")
      # Only a key challenge belongs to no account.
      raise ArgumentError unless (bytes == NO_SCOPE) == (type == :key_challenge)

      bytes
    end

    # The X-Wing combiner. OpenSSL refuses a point that gives an all-zero secret.
    def decapsulate(ciphertext, ephemeral)
      agreed = @x25519.derive(OpenSSL::PKey.new_raw_public_key("X25519", ephemeral))
      shared = @ml_kem.decapsulate(ciphertext)
      OpenSSL::Digest.digest("SHA3-256", shared + agreed + ephemeral + @x25519.raw_public_key + XWING_LABEL)
    end

    # The RFC 9180 key schedule in base mode, for one message.
    def key_schedule(shared, info)
      suite = "HPKE-v1".b + HPKE_SUITE
      context = "\0".b + OpenSSL::HMAC.digest("SHA256", "", suite + "psk_id_hash") + OpenSSL::HMAC.digest("SHA256", "", suite + "info_hash" + info)
      [ [ "key", 32 ], [ "base_nonce", 12 ] ].map do |label, length|
        OpenSSL::KDF.hkdf(suite + "secret", salt: shared, info: [ length ].pack("n") + suite + label + context, length: length, hash: "SHA256")
      end
    end

    def decrypt(key, nonce, sealed)
      cipher = OpenSSL::Cipher.new("aes-256-gcm").decrypt
      cipher.key = key
      cipher.iv = nonce
      cipher.auth_tag = sealed.byteslice(-TAG_LENGTH..)
      cipher.update(sealed.byteslice(0...-TAG_LENGTH)) + cipher.final
    end

    # length (4) | content | zeros, with no more zeros than fill the block.
    def unpad(padded)
      length = padded.unpack1("N")
      room = padded.bytesize - 4
      raise ArgumentError unless length.positive? && length <= room && room - length < BLOCK_LENGTH
      raise ArgumentError unless padded.byteslice((4 + length)..).count("^\0").zero?

      padded.byteslice(4, length)
    end
end
