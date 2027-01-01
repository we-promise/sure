# frozen_string_literal: true

# The credentials file a user exports from open-banking.io, which holds the API
# key, the private keys and the user they belong to. An account made before the
# post-quantum key has the old key as well, for the rows sealed to it.
class OpenBankingIoItem::Credentials
  Invalid = Class.new(StandardError)
  Unsupported = Class.new(Invalid)

  def self.parse(json)
    file = JSON.parse(json)
    attributes = {
      api_key: file.fetch("apiKey"), # pipelock:ignore
      private_key: file.dig("encryptionKey", "privateKey"),
      private_key_v3: file["encryptionKeyV3"],
      key_user: file["user"]
    }
    raise Invalid unless attributes.compact.values.all?(String)

    Provider::OpenBankingIo.new(**attributes)
    attributes
  rescue JSON::ParserError, KeyError, NoMethodError, TypeError, ArgumentError, Provider::OpenBankingIo::Error => e
    raise e.try(:error_type) == :unsupported ? Unsupported : Invalid
  end
end
