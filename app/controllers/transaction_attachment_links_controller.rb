class TransactionAttachmentLinksController < ApplicationController
  before_action :set_transaction
  before_action :set_permissions

  def create
    return deny_access unless @can_upload

    @transaction.attach_link(**link_params)
    respond_with_attachments(notice: t("transactions.attachments.link_added"))
  rescue ActiveRecord::RecordInvalid => e
    respond_with_attachments(alert: e.record.errors.full_messages.to_sentence)
  rescue Transaction::AttachmentLink::LimitReached => e
    respond_with_attachments(alert: e.message)
  end

  def destroy
    return deny_access unless @can_delete

    @transaction.attachment_links.find(params[:id]).destroy!
    respond_with_attachments(notice: t("transactions.attachments.link_removed"))
  end

  private
    def set_transaction
      @transaction = Current.family.transactions
                       .joins(entry: :account)
                       .merge(Account.accessible_by(Current.user))
                       .find(params[:transaction_id])
    end

    def set_permissions
      policy = AccountPolicy.new(Current.user, @transaction.entry.account)
      @can_upload = policy.annotate?
      @can_delete = policy.update?
    end

    def link_params
      { url: params[:url].to_s, title: params[:title].to_s }
    end

    def deny_access
      redirect_back_or_to transaction_path(@transaction), alert: t("accounts.not_authorized")
    end

    def respond_with_attachments(message)
      respond_to do |format|
        format.html { redirect_back_or_to transaction_path(@transaction), **message }
        format.turbo_stream do
          flash.now[message.keys.first] = message.values.first
          render "transaction_attachments/create"
        end
      end
    end
end
