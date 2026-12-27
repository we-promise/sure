class AccountDocumentsController < ApplicationController
  include AccountAuthorizable

  before_action :set_document, only: %i[show edit update destroy]

  # Every document the user can reach or, with an account, the content of that
  # account's Documents tab.
  def index
    return load_library if params[:account_id].blank?

    @account = accessible_accounts.find(params[:account_id])
    return redirect_to documents_tab_path(@account) unless turbo_frame_request?

    @documents = @account.documents.includes({ recurring_transaction: :merchant }, file_attachment: :blob).order(created_at: :desc)
    @visible_bill_ids = visible_bill_ids(@documents)
    render :tab, layout: false
  end

  def destroy_unused
    count = documents.unused.destroy_all.size
    redirect_after_change t(".success", count: count)
  end

  def show
    disposition = params[:disposition] == "attachment" ? "attachment" : "inline"
    redirect_to rails_blob_url(@document.file, disposition: disposition)
  end

  def new
    @document = AccountDocument.new(account: accessible_accounts.find_by(id: params[:account_id]),
                                    recurring_transaction: bills.find_by(id: params[:recurring_transaction_id]))
    # The form could not offer this account, and would save the file unfiled.
    return unless @document.account.nil? || require_account_permission!(@document.account, :annotate)

    load_options
  end

  def create
    @document = Current.family.account_documents.new(document_params)
    @document.owner = Current.user
    # Only a real upload: a signed blob id would attach someone else's file.
    upload = params.dig(:account_document, :file)
    @document.file.attach(upload) if upload.is_a?(ActionDispatch::Http::UploadedFile)
    return unless @document.account.nil? || require_account_permission!(@document.account, :annotate)

    if @document.save_within_limit
      redirect_after_change t(".success")
    else
      load_options
      render :new, status: :unprocessable_entity
    end
  end

  def edit
    return deny unless @document.annotatable_by?(Current.user)

    load_options
  end

  def update
    return deny unless @document.annotatable_by?(Current.user)

    source = @document.account
    @document.assign_attributes(document_params)

    if @document.account != source
      # Filing it elsewhere takes it away from the people the first account is shared with.
      return if source && !require_account_permission!(source, :write)
      return if @document.account && !require_account_permission!(@document.account, source ? :write : :annotate)

      @document.owner = source&.owner || Current.user if @document.account.nil?
    end

    if @document.save_within_limit
      redirect_after_change t(".success")
    else
      load_options
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    return deny unless @document.deletable_by?(Current.user)

    @document.destroy!
    redirect_after_change t(".success")
  end

  private
    def set_document
      @document = documents.find(params[:id])
    end

    def documents
      AccountDocument.accessible_by(Current.user)
    end

    def load_library
      @documents = documents.includes(:account, { recurring_transaction: :merchant }, file_attachment: :blob).order(created_at: :desc)
      @visible_bill_ids = visible_bill_ids(@documents)
      @unused_count = documents.unused.count
      @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t("breadcrumbs.documents"), nil ] ]
      render :index, layout: "settings"
    end

    def deny
      redirect_back_or_to account_documents_path, alert: t("accounts.not_authorized")
    end

    def accessible_accounts
      Current.user.accessible_accounts
    end

    def bills
      Current.family.recurring_transactions.accessible_by(Current.user).where.not(status: "suggested")
    end

    # A document can be readable by someone who cannot see the bill it points at.
    def visible_bill_ids(documents)
      bills.where(id: documents.filter_map(&:recurring_transaction_id)).ids.to_set
    end

    # Moving a filed document takes write access to both accounts.
    def load_options
      source_id = @document.account_id_in_database
      level = source_id ? :write : :annotate
      @can_move = source_id.nil? || AccountPolicy.new(Current.user, accessible_accounts.find(source_id)).update?
      @accounts = accessible_accounts.order(:name).select { |account| AccountPolicy.new(Current.user, account).permits?(level) }
      @bills = bills.includes(:merchant).select(&:display_name).sort_by { _1.display_name.downcase }
    end

    # Ids are looked up within what the user can see, so a foreign one reads as
    # not found rather than being assigned.
    # A field left out of the form keeps its value: the form omits the ones the
    # user may not change.
    def document_params
      fields = params.require(:account_document)
      attributes = fields.slice(:name, :category).permit(:name, :category).to_h.symbolize_keys

      if fields.key?(:account_id)
        attributes[:account] = (accessible_accounts.find(fields[:account_id]) if fields[:account_id].present?)
      end
      if fields.key?(:recurring_transaction_id)
        bill_id = fields[:recurring_transaction_id].presence
        attributes[:recurring_transaction] = (bills.find(bill_id) if bill_id)
      end

      attributes
    end

    def documents_tab_path(account)
      account_path(account, tab: "documents")
    end

    def redirect_after_change(notice)
      flash[:notice] = notice
      path = url_from(request.referer) ||
        (@document&.account ? documents_tab_path(@document.account) : account_documents_path)

      respond_to do |format|
        format.html { redirect_to path, status: :see_other }
        format.turbo_stream { stream_redirect_to path }
      end
    end
end
