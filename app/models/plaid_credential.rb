# A named set of Plaid API keys (one Plaid team's client id and secret) that a
# family links items with, instead of the instance's keys. Each Plaid team has
# its own Item quota, so a household can spread its logins over several teams.
#
# An item records the set it was linked with: Plaid binds an access token to
# the client that created it, so every later call for that item has to use the
# same keys. An item without a set uses the instance's keys.
class PlaidCredential < ApplicationRecord
  # Left at ProviderItemOwnable's default credential scope, so only admins
  # manage and link with a set. The owner records whose Plaid team the keys
  # belong to, and is shown wherever an admin picks a set.
  include Encryptable, ProviderItemOwnable

  enum :plaid_region, { us: "us", eu: "eu" }, validate: true

  if encryption_ready?
    encrypts :secret
  end

  belongs_to :family
  has_many :plaid_items, dependent: :restrict_with_error

  # Keys are pasted from the Plaid Dashboard; Plaid rejects a trailing space or
  # newline as INVALID_API_KEYS.
  normalizes :client_id, :secret, with: ->(value) { value.strip }

  validates :name, presence: true, uniqueness: { scope: :family_id }
  validates :client_id, :secret, presence: true
  # A lambda so that loading the model doesn't load the Plaid gem.
  validates :environment, inclusion: { in: ->(_) { Plaid::Configuration::Environment.keys } }
  validate :connection_keys_unchanged_while_in_use, on: :update
  validate :eu_keys_only_for_an_eu_family, if: :will_save_change_to_plaid_region?

  scope :ordered, -> { order(:name) }

  class << self
    # The sets a user may link with: every set in the family for an admin.
    def usable_by(user)
      user&.admin? ? all : none
    end
  end

  def in_use?
    plaid_items.exists?
  end

  # Built per set rather than through Rails.application.config.plaid, which
  # holds the instance's keys.
  def provider
    Provider::Plaid.new(plaid_configuration, region: plaid_region.to_sym)
  end

  private
    # ProviderItemOwnable gives a record without an owner a default one on
    # every save. A set loses its owner when that user is deleted, and keeps
    # none until an admin picks one, so that saving it for another reason, such
    # as a rotated secret, doesn't hand it to whoever is editing.
    def assign_default_owner
      super if new_record?
    end

    def plaid_configuration
      Plaid::Configuration.new.tap do |config|
        config.server_index = Plaid::Configuration::Environment[environment]
        config.api_key["PLAID-CLIENT-ID"] = client_id
        config.api_key["PLAID-SECRET"] = secret
      end
    end

    # An item's access token works only with the client, region and environment
    # that created it. The secret may still be rotated.
    def connection_keys_unchanged_while_in_use
      changed_keys = %w[client_id plaid_region environment] & changed
      return if changed_keys.empty? || !in_use?

      changed_keys.each { |attribute| errors.add(attribute, :locked_while_in_use) }
    end

    # EU keys only connect banks for a family in the EU, as with the instance's
    # EU keys (Family#can_connect_plaid_eu?). A set already saved keeps its
    # region if the family's country changes later.
    def eu_keys_only_for_an_eu_family
      errors.add(:plaid_region, :eu_family_only) if eu? && !family&.eu?
    end
end
