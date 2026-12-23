class AkahuItemsController < ProviderItemsController
  private

    # A blank token keeps the stored one; a new connection still needs both.
    def item_params
      permitted = params.require(:akahu_item).permit(:name, :sync_start_date, :app_token, :user_token)
      permitted.delete(:app_token) if permitted[:app_token].blank?
      permitted.delete(:user_token) if permitted[:user_token].blank?
      permitted
    end

    # A new token clears a connection Akahu rejected and syncs it again.
    def resync_on_new_credentials?
      true
    end

    def setup_requires_successful_fetch?
      true
    end
end
