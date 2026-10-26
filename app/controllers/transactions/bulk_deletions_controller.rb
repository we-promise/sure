class Transactions::BulkDeletionsController < ApplicationController
  def create
    # Exclude split children from bulk delete - they must be deleted via unsplit on parent
    # Only allow deletion from accounts where user has owner or full_control permission
    writable_account_ids = writable_accounts.pluck(:id)
    entries_scope = Current.family.entries
                      .where(account_id: writable_account_ids)
                      .where(parent_entry_id: nil)
    # destroy_by returns every record it tried, including ones a before_destroy
    # guard kept (e.g. entries of a settled bond position), so count what went.
    attempted = entries_scope.destroy_by(id: bulk_delete_params[:entry_ids])
    destroyed = attempted.select(&:destroyed?)
    skipped_count = attempted.size - destroyed.size
    destroyed.map(&:account).uniq.each(&:sync_later)

    notice = t(".deleted", count: destroyed.size)
    notice = "#{notice}. #{t(".skipped", count: skipped_count)}" if skipped_count.positive?
    redirect_back_or_to transactions_url, notice: notice
  end

  private
    def bulk_delete_params
      params.require(:bulk_delete).permit(entry_ids: [])
    end

    def writable_accounts
      Current.family.accounts.writable_by(Current.user)
    end
end
