module SimplefinAccountSettings
  extend ActiveSupport::Concern

  included do
    after_action :update_simplefin_settings, only: :update, if: :account_updated?
  end

  private
    def update_simplefin_settings
      settings = params.permit(account: { simplefin: [ :cost_basis_override ] }).dig(:account, :simplefin)
      return unless settings&.key?(:cost_basis_override)

      provider = @account.provider_account_for("SimplefinAccount")
      return unless provider

      provider.cost_basis_override = settings[:cost_basis_override].presence
      return unless provider.will_save_change_to_cost_basis_override?

      if provider.save
        # A normal sync only reapplies crypto holdings when the feed changes.
        if @account.accountable_type == "Crypto" && provider.raw_holdings_payload.present?
          SimplefinHoldingsApplyJob.perform_later(provider.id)
        else
          provider.simplefin_item.sync_later
        end
      else
        add_provider_alert(provider.errors.full_messages.to_sentence)
      end
    end

    def add_provider_alert(message)
      flash.delete(:notice)
      flash[:alert] = [ flash[:alert].presence, message ].compact.join(" ")
    end
end
