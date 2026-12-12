# frozen_string_literal: true

class WebullItemsController < ProviderItemsController
  private

    def item_params
      permitted = params.require(:webull_item).permit(:name, :sync_start_date, :app_key, :app_secret)
      # A blank secret on an edit keeps the stored one.
      permitted.delete(:app_secret) if @webull_item&.persisted? && permitted[:app_secret].blank?
      permitted
    end
end
