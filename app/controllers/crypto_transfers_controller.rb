class CryptoTransfersController < ApplicationController
  include StreamExtensions

  before_action :set_account

  def new
    @transfer = Crypto::TransferForm.new(accounts)
  end

  def create
    @transfer = Crypto::TransferForm.new(transfer_params.merge(accounts))

    if @transfer.save
      flash[:notice] = t(".success")

      respond_to do |format|
        format.html { redirect_back_or_to account_path(@account) }
        format.turbo_stream { stream_redirect_back_or_to account_path(@account) }
      end
    else
      render :new, status: :unprocessable_entity, formats: [ :html ]
    end
  end

  private
    def set_account
      @account = Crypto::TransferForm.eligible(accessible_accounts).find(params[:account_id])
      require_account_permission!(@account)
    end

    def accounts
      { from_account: @account, to_accounts: accessible_accounts.writable_by(Current.user) }
    end

    def transfer_params
      params.require(:crypto_transfer).permit(:to_account_id, :security_id, :date, :sent_qty, :received_qty)
    end
end
