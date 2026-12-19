# AccountProvider refuses to link a provider to an account that holds bond
# positions: the provider would report the same bonds as securities. Every
# provider's link flow calls create! or save!, so the refusal surfaces here as
# a message on the account instead of an error page.
module BondPositionLinkGuard
  extend ActiveSupport::Concern

  included do
    rescue_from ActiveRecord::RecordInvalid, with: :handle_refused_bond_account_link
  end

  private
    def handle_refused_bond_account_link(error)
      record = error.record
      raise error unless record.is_a?(AccountProvider) && record.errors.of_kind?(:account, :holds_bond_positions)

      redirect_to account_path(record.account), alert: record.errors.full_messages.to_sentence, status: :see_other
    end
end
