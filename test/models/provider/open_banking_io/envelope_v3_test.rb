# frozen_string_literal: true

require "test_helper"

class Provider::OpenBankingIo::EnvelopeV3Test < ActiveSupport::TestCase
  include OpenBankingIoEnvelopes

  EnvelopeV3 = Provider::OpenBankingIo::EnvelopeV3

  test "numbers the types as every client does" do
    assert_equal v3_vectors["types"].transform_keys { |name| name.underscore.to_sym }, EnvelopeV3::TYPES
  end

  test "opens the vectors of the two drafts it follows, each with its own key" do
    skip_without_ml_kem

    v3_vectors["official"].each do |vector|
      assert_equal listed_content(vector), opened(vector, EnvelopeV3.new(vector["encryptionKeyV3"])), vector["name"]
    end
  end

  test "opens every valid vector" do
    skip_without_ml_kem

    v3_vectors["valid"].each { |vector| assert_equal listed_content(vector), opened(vector), vector["name"] }
    assert_equal({ "amount" => "-100", "currency" => "EUR", "balanceType" => "ITBD", "user" => "customer-1" }, opened(v3_vector("balance below zero")))
  end

  test "refuses every invalid vector" do
    skip_without_ml_kem

    v3_vectors["invalid"].each do |vector|
      assert_raises(ArgumentError, OpenSSL::OpenSSLError, vector["name"]) { opened(vector) }
    end
    # Without the UUID check these count as sixteen zero bytes, the scope of a key challenge.
    assert_raises(ArgumentError) { opened(v3_vector("key check").merge("scope" => "@" * 32)) }
  end

  test "lists the fields of its type, and refuses content the format forbids or that names another user" do
    v3_vectors["valid"].each do |vector|
      assert_equal listed_content(vector), EnvelopeV3.listed_fields(type(vector), bytes(vector["plaintext"]), user: "customer-1"), vector["name"]
    end
    v3_vectors["invalidContent"].each do |vector|
      assert_raises(ArgumentError, JSON::ParserError, vector["name"]) { EnvelopeV3.listed_fields(type(vector), bytes(vector["plaintext"]), user: "customer-1") }
    end
    assert_raises(JSON::ParserError) { EnvelopeV3.listed_fields(:display_name, '/* Ruby reads this as JSON unless told not to */{"displayName":"Household"}') }
    assert_equal "CRDT", EnvelopeV3.listed_fields(:transaction, '{"amount":"1","currency":"EUR","creditDebitIndicator":"CRDT"}')["creditDebitIndicator"]
  end

  test "refuses a number in every field the vectors name" do
    v3_vectors["valid"].each do |vector|
      content = JSON.parse(bytes(vector["plaintext"]))
      (content.keys - [ "addedLater" ]).each do |name|
        assert_raises(ArgumentError, name) { EnvelopeV3.listed_fields(type(vector), content.merge(name => 1).to_json) }
      end
    end
  end

  test "reads an account of any user when it does not know its own" do
    other = v3_vector("account of another user", "invalidContent")

    [ nil, "" ].each { |user| assert_equal "customer-2", EnvelopeV3.listed_fields(:account, bytes(other["plaintext"]), user: user)["user"] }
  end

  test "a key string that is not one is refused" do
    (v3_vectors["invalidKeyStrings"].pluck("key") + [ nil, "", OpenBankingIoEnvelopes::PRIVATE_KEY_BASE64 ]).each do |key|
      error = assert_raises(Provider::OpenBankingIo::Error, key.inspect) { Provider::OpenBankingIo::Envelope.new(private_key_v3: key) }
      assert_equal :configuration_error, error.error_type
    end
    assert_raises(Provider::OpenBankingIo::Error) { Provider::OpenBankingIo::Envelope.new(private_key: PRIVATE_KEY_BASE64, private_key_v3: " ") }
  end

  test "says what it needs where OpenSSL has no ML-KEM" do
    # Not Digest#squeeze: where OpenSSL does not implement it, Mocha cannot put it back.
    OpenSSL::PKey.stubs(:read).raises(OpenSSL::PKey::PKeyError)

    error = assert_raises(Provider::OpenBankingIo::Error) { EnvelopeV3.new(v3_key) }
    assert_equal [ :unsupported, "open-banking.io's post-quantum key needs OpenSSL 3.5 or newer" ], [ error.error_type, error.message ]
  end

  private
    def opened(vector, reader = EnvelopeV3.new(v3_key, user: "customer-1"))
      reader.open(type(vector), vector["scope"], bytes(vector["envelope"]))
    end

    def type(vector)
      EnvelopeV3::TYPES.key(vector["type"])
    end

    def bytes(hex)
      [ hex ].pack("H*")
    end

    # A reader leaves out empty fields and the ones it does not know.
    def listed_content(vector)
      JSON.parse(bytes(vector["plaintext"])).compact.except("addedLater")
    end
end
