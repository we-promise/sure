# frozen_string_literal: true

class Api::V1::TransactionAttachmentLinksController < Api::V1::BaseController
  include Api::V1::TransactionLookup

  before_action -> { authorize_scope!(:write) }
  before_action -> { load_accessible_transaction(params[:transaction_id]) }

  def create
    return unless require_api_account_permission!(@entry.account, :annotate)

    link = @transaction.attach_link(url: params[:url].to_s, title: params[:title].to_s)
    render_json(link.slice(:id, :url, :title))
  rescue ActiveRecord::RecordInvalid => e
    render_validation_error(e.record.errors.full_messages.to_sentence, e.record.errors.full_messages)
  rescue Transaction::AttachmentLink::LimitReached => e
    render_validation_error(e.message)
  end

  def destroy
    return unless require_api_account_permission!(@entry.account, :write, resource: "attachment link")

    link = @transaction.attachment_links.find_by(id: params[:id]) if valid_uuid?(params[:id])
    return render_json({ error: "not_found", message: "Attachment link not found" }, status: :not_found) unless link

    link.destroy!
    head :no_content
  end
end
