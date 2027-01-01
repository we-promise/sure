# frozen_string_literal: true

# Opens what open-banking.io sealed to the user's keys. The first byte of an envelope is its version and picks
# the key: 0x03 is EnvelopeV3, and 0x01 is version | ephemeral P-256 public key (65) | nonce (12) | tag (16) | ciphertext.
class Provider::OpenBankingIo::Envelope
  VERSION = 1
  HEADER_FORMAT = "Ca65a12a16a*"
  HEADER_LENGTH = 94
  CURVE = "prime256v1"
  HKDF_SALT = ("\0" * 32).b.freeze
  HKDF_INFO = "bank.core.ci/zk/v1"

  def initialize(private_key: nil, private_key_v3: nil, user: nil)
    @private_key = read_private_key(private_key) if private_key.present?
    @v3 = Provider::OpenBankingIo::EnvelopeV3.new(private_key_v3, user: user) unless private_key_v3.nil?
    raise ArgumentError unless @private_key || @v3
  rescue OpenSSL::PKey::PKeyError, ArgumentError
    raise Provider::OpenBankingIo::Error.new("open-banking.io private key is not valid", :configuration_error)
  end

  # The fields in the envelope of this type and account.
  def open(type, account_id, envelope)
    # A v3 key seals the currency and the direction too, so with one only a display name or a uid may be missing.
    raise ArgumentError if envelope.blank? && @v3 && %i[display_name uid].exclude?(type)
    return {} if envelope.blank?

    bytes = Base64.strict_decode64(envelope)
    return @v3.open(type, account_id, bytes) if @v3 && bytes.getbyte(0) == Provider::OpenBankingIo::EnvelopeV3::VERSION

    fields = JSON.parse(decrypt(bytes))
    raise ArgumentError unless fields.is_a?(Hash)

    fields
  rescue OpenSSL::OpenSSLError, ArgumentError, JSON::ParserError
    # Their messages can quote what was decrypted.
    raise Provider::OpenBankingIo::DecryptionError.new("open-banking.io data could not be decrypted with this private key", :unauthorized), cause: nil
  end

  private

    def read_private_key(private_key)
      # The empty passphrase keeps OpenSSL from prompting for one on the terminal.
      key = OpenSSL::PKey.read(Base64.strict_decode64(private_key.to_s.gsub(/\s/, "")), "")
      raise ArgumentError unless key.is_a?(OpenSSL::PKey::EC) && key.private? && key.group.curve_name == CURVE

      key
    end

    def decrypt(bytes)
      raise ArgumentError if @private_key.nil? || bytes.bytesize < HEADER_LENGTH

      version, public_key, nonce, tag, ciphertext = bytes.unpack(HEADER_FORMAT)
      raise ArgumentError unless version == VERSION

      point = OpenSSL::PKey::EC::Point.new(@private_key.group, OpenSSL::BN.new(public_key, 2))

      cipher = OpenSSL::Cipher.new("aes-256-gcm").decrypt
      cipher.key = OpenSSL::KDF.hkdf(@private_key.dh_compute_key(point), salt: HKDF_SALT, info: HKDF_INFO, length: 32, hash: "SHA256")
      cipher.iv = nonce
      cipher.auth_tag = tag
      cipher.update(ciphertext) + cipher.final
    end
end
