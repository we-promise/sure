# frozen_string_literal: true

module OpenfeedTestHelper
  # Generating an RSA key is slow, so each test process makes one pair
  def self.app_key = @app_key ||= Provider::Openfeed::Keys.generate
  def self.dpop_key = @dpop_key ||= Provider::Openfeed::Keys.generate

  def self.keys = { app_private_key: app_key, dpop_private_key: dpop_key }

  def self.proofs = Provider::Openfeed::Proofs.new(client_id: "app-123", app_key: app_key, dpop_key: dpop_key)
  def self.connection = Provider::Openfeed::Connection.new(proofs: proofs)
end
