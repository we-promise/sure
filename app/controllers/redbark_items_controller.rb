# frozen_string_literal: true

class RedbarkItemsController < ProviderItemsController
  private

    def item_params
      permitted = params.require(:redbark_item).permit(:name, :sync_start_date, :api_key)
      permitted.delete(:api_key) if @redbark_item&.persisted? && permitted[:api_key].blank?
      permitted
    end

    def resync_on_new_credentials?
      true
    end
end
