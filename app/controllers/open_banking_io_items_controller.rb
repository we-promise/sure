# frozen_string_literal: true

class OpenBankingIoItemsController < ProviderItemsController
  MAX_CREDENTIALS_SIZE = 64.kilobytes

  before_action :read_credentials, only: %i[create update]

  private

    # No file on an edit keeps the stored credentials.
    def read_credentials
      file = params.require(:open_banking_io_item)[:credentials_file]
      @credentials = file.blank? && action_name == "update" ? {} : OpenBankingIoItem::Credentials.parse(file.try(:read, MAX_CREDENTIALS_SIZE).to_s)
    rescue OpenBankingIoItem::Credentials::Unsupported
      render_provider_panel(provider_key, alert: t("open_banking_io_items.errors.unsupported_key"))
    rescue OpenBankingIoItem::Credentials::Invalid
      render_provider_panel(provider_key, alert: t("open_banking_io_items.errors.invalid_credentials"))
    end

    def item_params
      params.require(:open_banking_io_item).permit(:name, :sync_start_date).merge(@credentials)
    end

    # A new file clears a connection open-banking.io rejected and syncs it again.
    def resync_on_new_credentials?
      true
    end

    def setup_requires_successful_fetch?
      true
    end
end
