class TransactionAttachmentsController < ApplicationController
  before_action :set_transaction
  before_action :set_attachment, only: [ :show, :destroy ]
  before_action :set_permissions, only: [ :create, :destroy ]

  def show
    disposition = params[:disposition] == "attachment" ? "attachment" : "inline"
    redirect_to rails_blob_url(@attachment, disposition: disposition)
  end

  def create
    unless @can_upload
      redirect_back_or_to transaction_path(@transaction.entry), alert: t("accounts.not_authorized")
      return
    end

    files = Array.wrap(params[:attachments] || params[:attachment]).compact_blank
    Transaction::AttachmentUpload.new(@transaction).call(files, deduplicate: false)
    message = files.one? ? t("transactions.attachments.uploaded_one") : t("transactions.attachments.uploaded_many", count: files.size)
    respond_to do |format|
      format.html { redirect_back_or_to transaction_path(@transaction.entry), notice: message }
      format.turbo_stream { flash.now[:notice] = message }
    end
  rescue Transaction::AttachmentUpload::Invalid => e
    message = e.is_a?(Transaction::AttachmentUpload::InvalidFile) ? t("transactions.attachments.failed_upload", error: e.message) : e.message
    respond_to do |format|
      format.html { redirect_back_or_to transaction_path(@transaction.entry), alert: message }
      format.turbo_stream { flash.now[:alert] = message }
    end
  rescue => e
    log_attachment_failure(e)
    respond_to do |format|
      format.html { redirect_back_or_to transaction_path(@transaction.entry), alert: t("transactions.attachments.upload_failed") }
      format.turbo_stream { flash.now[:alert] = t("transactions.attachments.upload_failed") }
    end
  end

  def destroy
    unless @can_delete
      redirect_back_or_to transaction_path(@transaction.entry), alert: t("accounts.not_authorized")
      return
    end

    @transaction.purge_attachment(@attachment)
    message = t("transactions.attachments.attachment_deleted")
    respond_to do |format|
      format.html { redirect_back_or_to transaction_path(@transaction.entry), notice: message }
      format.turbo_stream { flash.now[:notice] = message }
    end
  rescue => e
    log_attachment_failure(e)
    respond_to do |format|
      format.html { redirect_back_or_to transaction_path(@transaction.entry), alert: t("transactions.attachments.delete_failed") }
      format.turbo_stream { flash.now[:alert] = t("transactions.attachments.delete_failed") }
    end
  end

  private

    def log_attachment_failure(error)
      logger.error "Transaction attachment #{action_name} failed: #{error.class}\n#{Rails.backtrace_cleaner.clean(error.backtrace).join("\n")}"
    end

    def set_transaction
      @transaction = Current.family.transactions
                       .joins(entry: :account)
                       .merge(Account.accessible_by(Current.user))
                       .find(params[:transaction_id])
    end

    def set_attachment
      @attachment = @transaction.attachments.find(params[:id])
    end

    def set_permissions
      policy = AccountPolicy.new(Current.user, @transaction.entry.account)
      @can_upload = policy.annotate?
      @can_delete = policy.update?
    end
end
