class Transactions::BulkDeletionsController < ApplicationController
  def create
    # Exclude split children from bulk delete - they must be deleted via unsplit on parent
    # Only allow deletion from accounts where user has owner or full_control permission
    writable_account_ids = writable_accounts.pluck(:id)
    entries_scope = Current.family.entries
                      .where(account_id: writable_account_ids)
                      .where(parent_entry_id: nil)
    # Entries are destroyed one by one so a guarded entry is kept without
    # aborting the rest: a split whose part is a transfer leg, or an entry of a
    # settled bond position (its before_destroy guard raises RecordNotDestroyed).
    kept_split = []
    skipped_count = 0
    destroyed = entries_scope.where(id: bulk_delete_params[:entry_ids]).filter_map do |entry|
      entry.destroy_unless_split_part_transferred!
    rescue Entry::SplitPartTransferredError
      kept_split << entry
      nil
    rescue ActiveRecord::RecordNotDestroyed
      skipped_count += 1
      nil
    end
    destroyed.map(&:account).uniq.each(&:sync_later)

    notice = t(".deleted", count: destroyed.size)
    notice = "#{notice}. #{t(".skipped", count: skipped_count)}" if skipped_count.positive?
    flash[:alert] = t(".part_transferred", count: kept_split.size) if kept_split.any?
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
