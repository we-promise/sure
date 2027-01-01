# frozen_string_literal: true

require "test_helper"

class Provider::OpenBankingIo::EnvelopeTest < ActiveSupport::TestCase
  include OpenBankingIoEnvelopes

  # open-banking.io's own test vector, sealed by its server code. The key pair was made for it.
  VECTOR_KEY = "MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgHVcoGPPhTUfHuDKtVYVTiwUzJiGUyw1OE9WqRey5LaehRANCAAQ2Zn512i7CDHl2xrppkZlUnL18DISNOFZzIdWVY2vH4h3RRl/mvejPbWEyEPLRhxIlda4CiY909n/e0BjbFJqs" # pipelock:ignore
  VECTOR = "AQRL17l/tEDrVROxka0pnI7SZDmqk4EF5ERWifD4AZzuzi6tSUm/41wLzj7OfmLZ06PiKWyrXBKvvP2+aqOf1umGRNy4mFazHuJKvnU7elqrjOpwm25zkr+95PCKFpsxb30GP0fl39InOuObDTk+BugBoLeV"

  test "opens the service's own test vector" do
    assert_equal({ "displayName" => "Drift" }, Provider::OpenBankingIo::Envelope.new(private_key: VECTOR_KEY).open(:display_name, V3_ACCOUNT_ID, VECTOR))
  end

  test "a missing envelope has no fields" do
    assert_equal({}, envelope.open(:account, V3_ACCOUNT_ID, nil))
  end

  test "each row opens with the key its first byte names" do
    skip_without_ml_kem
    only_v3, both = [ {}, { private_key: PRIVATE_KEY_BASE64 } ].map do |keys|
      Provider::OpenBankingIo::Envelope.new(private_key_v3: v3_key, **keys)
    end

    assert_equal [ { "displayName" => "Household", "user" => "customer-1" }, { "displayName" => "Daily" } ],
                 [ v3_envelope("display name"), seal({ displayName: "Daily" }) ].map { |sealed| both.open(:display_name, V3_ACCOUNT_ID, sealed) }
    assert_equal({ "displayName" => "Household", "user" => "customer-1" }, only_v3.open(:display_name, V3_ACCOUNT_ID, v3_envelope("display name")))
    assert_raises(Provider::OpenBankingIo::DecryptionError) { only_v3.open(:display_name, V3_ACCOUNT_ID, seal({ displayName: "Daily" })) }
    assert_raises(Provider::OpenBankingIo::DecryptionError) { both.open(:display_name, "a1", v3_envelope("display name")) }
  end

  test "with a v3 key only a display name or a uid may be missing" do
    Provider::OpenBankingIo::EnvelopeV3.stubs(:new).returns(stub)
    both = Provider::OpenBankingIo::Envelope.new(private_key: PRIVATE_KEY_BASE64, private_key_v3: "a key")

    assert_equal [ {}, {} ], %i[display_name uid].map { |type| both.open(type, V3_ACCOUNT_ID, nil) }
    %i[account balance transaction].each do |type|
      assert_raises(Provider::OpenBankingIo::DecryptionError, type.to_s) { both.open(type, V3_ACCOUNT_ID, "") }
    end
  end

  test "an envelope it cannot open raises an error that quotes none of it" do
    sealed = Base64.strict_decode64(seal({ amount: "12.34" }))
    tampered = sealed.dup.tap { |bytes| bytes.setbyte(-1, bytes.getbyte(-1) ^ 1) }

    {
      "sealed to another key" => seal({ amount: "12.34" }, key: OpenSSL::PKey::EC.generate("prime256v1")),
      "a newer version" => seal({ amount: "12.34" }, version: 2),
      "not a JSON object" => seal([ "12.34" ]),
      "sealed to a v3 key, which it has none of" => Base64.strict_encode64("\x03".b + sealed),
      "tampered with" => Base64.strict_encode64(tampered),
      "cut short" => Base64.strict_encode64(sealed.first(60)),
      "a bad public key" => Base64.strict_encode64("\x01".b + "\x04".b + "\xff".b * 120),
      "not base64" => "%%%"
    }.each do |reason, value|
      error = assert_raises(Provider::OpenBankingIo::DecryptionError, reason) { envelope.open(:transaction, V3_ACCOUNT_ID, value) }
      assert_equal "open-banking.io data could not be decrypted with this private key", error.message
      assert_nil error.cause
    end
  end

  test "only a P-256 private key is accepted, and one key is needed" do
    {
      "missing" => nil,
      "blank" => "",
      "not a key" => Base64.strict_encode64("nonsense"),
      "RSA" => Base64.strict_encode64(OpenSSL::PKey::RSA.new(2048).private_to_der),
      "another curve" => Base64.strict_encode64(OpenSSL::PKey::EC.generate("secp384r1").private_to_der),
      "public half" => Base64.strict_encode64(PRIVATE_KEY.public_to_der)
    }.each do |reason, key|
      error = assert_raises(Provider::OpenBankingIo::Error, reason) { Provider::OpenBankingIo::Envelope.new(private_key: key) }
      assert_equal :configuration_error, error.error_type
    end
  end

  private
    def envelope
      Provider::OpenBankingIo::Envelope.new(private_key: PRIVATE_KEY_BASE64)
    end
end
