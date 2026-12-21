class UpItemsController < ProviderItemsController
  private

    # A blank token keeps the stored one; a new connection still needs one.
    def item_params
      permitted = params.require(:up_item).permit(:name, :sync_start_date, :access_token)
      permitted.delete(:access_token) if permitted[:access_token].blank?
      permitted
    end
end
