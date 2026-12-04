module ZakahAccountForm
  extend ActiveSupport::Concern

  private
    def account_answers(*fields)
      accounts = params[:accounts]
      return {} unless accounts.is_a?(ActionController::Parameters)

      accounts.permit(accounts.keys.index_with { fields }).to_h
    end

    def render_invalid_setting(error)
      # Access may have been revoked since the form was loaded.
      raise ActiveRecord::RecordNotFound if error.record.errors.of_kind?(:account, :inaccessible)

      yield
      @invalid_setting = error.record
      render :edit, status: :unprocessable_entity
    end
end
