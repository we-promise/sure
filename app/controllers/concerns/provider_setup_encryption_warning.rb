module ProviderSetupEncryptionWarning
  extend ActiveSupport::Concern

  private
    # For pages that save provider credentials on a self-hosted install: warn
    # when Active Record encryption isn't configured, or, failing that, when
    # its keys were derived from a publicly known SECRET_KEY_BASE, so anyone can
    # compute them. Explicit keys don't depend on SECRET_KEY_BASE.
    def set_encryption_warning_context
      self_hosted = Rails.configuration.app_mode.self_hosted?
      @provider_setup_encryption_warning = self_hosted && !ActiveRecordEncryptionConfig.ready?
      @provider_setup_compromised_secret_warning = self_hosted && !@provider_setup_encryption_warning &&
        !ActiveRecordEncryptionConfig.explicitly_configured? &&
        ActiveRecordEncryptionConfig.using_known_compromised_secret_key_base?
    end
end
