# frozen_string_literal: true

module OpenfeedItem::Provided
  extend ActiveSupport::Concern

  def openfeed_auth
    return nil unless registered?

    Provider::Openfeed::Auth.new(
      client_id: client_id,
      connection: openfeed_connection
    )
  end

  def openfeed_provider
    return nil unless registered? && connected?

    Provider::Openfeed.new(
      connection: openfeed_connection,
      token_source: method(:fresh_access_token)
    )
  end

  private
    def openfeed_connection
      Provider::Openfeed::Connection.new(
        proofs: Provider::Openfeed::Proofs.new(
          client_id: client_id,
          app_key: app_private_key,
          dpop_key: dpop_private_key
        )
      )
    end
end
