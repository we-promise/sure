# frozen_string_literal: true

# The bunq connection on the provider kit: connecting, syncing, account linking
# and setup all run through ProviderItemsController. What bunq adds is how its
# credentials are taken and what the panel says when a connection cannot be made.
class BunqItemsController < ProviderItemsController
  private

    # An existing connection keeps its API context unless a new key is given: the
    # installation bunq issued is bound to that key, and blank must not overwrite
    # it. `api_base_url` accepts only the "production"/"sandbox" choices of the
    # setup form (the model refuses any other host), and is stored as the URL the
    # client expects or not at all.
    def item_params
      permitted = params.require(:bunq_item).permit(:name, :sync_start_date, :api_key, :api_base_url)
      permitted.delete(:api_key) if @bunq_item&.persisted? && permitted[:api_key].blank?

      if permitted.key?(:api_base_url)
        base_url = permitted[:api_base_url].to_s.strip
        permitted[:api_base_url] = case base_url
        when "", "production", Provider::Bunq::PRODUCTION_BASE_URL then nil
        when "sandbox", Provider::Bunq::SANDBOX_BASE_URL then Provider::Bunq::SANDBOX_BASE_URL
        else base_url
        end
      end

      permitted
    end
end
