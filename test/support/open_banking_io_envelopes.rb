# frozen_string_literal: true

# Seals data the way open-banking.io does, so tests read real envelopes.
module OpenBankingIoEnvelopes
  PRIVATE_KEY = OpenSSL::PKey::EC.generate("prime256v1")
  PRIVATE_KEY_BASE64 = Base64.strict_encode64(PRIVATE_KEY.private_to_der)
  V3_ACCOUNT_ID = "00112233-4455-6677-8899-aabbccddeeff"
  V3_IBAN = "DE89370400440532013000" # pipelock:ignore

  def seal(fields, key: PRIVATE_KEY, version: 1)
    ephemeral = OpenSSL::PKey::EC.generate("prime256v1")
    nonce = OpenSSL::Random.random_bytes(12)
    cipher = OpenSSL::Cipher.new("aes-256-gcm").encrypt
    cipher.key = OpenSSL::KDF.hkdf(ephemeral.dh_compute_key(key.public_key), salt: "\0" * 32, info: "bank.core.ci/zk/v1", length: 32, hash: "SHA256")
    cipher.iv = nonce
    ciphertext = cipher.update(fields.to_json) + cipher.final

    Base64.strict_encode64([ version ].pack("C") + ephemeral.public_key.to_octet_string(:uncompressed) + nonce + cipher.auth_tag + ciphertext)
  end

  # open-banking.io's own vectors for envelope v3, copied unchanged.
  def v3_vectors
    @@v3_vectors ||= JSON.parse(file_fixture("open_banking_io/envelope-v3-kat.json").read)
  end

  def v3_key
    v3_vectors["encryptionKeyV3"]
  end

  def v3_vector(name, list = "valid")
    v3_vectors[list].find { |vector| vector["name"] == name }
  end

  def v3_envelope(name)
    Base64.strict_encode64([ v3_vector(name).fetch("envelope") ].pack("H*"))
  end

  # An account as the API returns it, sealed to the vectors' key. Its clear columns say something else than its envelopes.
  def v3_account
    { id: V3_ACCOUNT_ID, aspspName: "Test Bank", currency: "XXX", needsReconnect: false,
      enc: v3_envelope("all fields of an account"), displayNameEnc: v3_envelope("display name"), uidEnc: v3_envelope("uid"),
      balances: [ { type: "CLBD", currency: "SEK", capturedAt: "2026-05-04T10:00:00Z", enc: v3_envelope("all fields of a balance") } ] }
  end

  # CI runs on Ubuntu 24.04, which has OpenSSL 3.0.
  def skip_without_ml_kem
    skip "ML-KEM needs OpenSSL 3.5 or newer" if OpenSSL::OPENSSL_VERSION_NUMBER < 0x30500000
  end
end
