# ResetKindsOfPendingTransferMatches returned every pending auto-match to the
# standard kind, so unconfirmed transfers counted as both income and spending.
# Pending matches take their transfer kinds again unless the family confirms
# matches first (require_transfer_match_confirmation, off by default), so give
# them back to every pending match whose legs are still both standard and not
# locked (Transfer#match_may_apply_kinds?). A pending transfer with kinds of
# its own predates the match's kinds and keeps them.
#
# The kinds depend on the account types and may set the Investment
# Contributions category, so Transfer#apply_kinds! sets them rather than SQL.
# Each match is applied on its own savepoint: one whose legs fail to save is
# logged and left as it is instead of failing the deploy.
class RestoreKindsOfPendingTransferMatches < ActiveRecord::Migration[8.1]
  def up
    Family.reset_column_information
    Transfer.reset_column_information

    Family.where(require_transfer_match_confirmation: false).find_each do |family|
      family.pending_transfer_matches.find_each do |transfer|
        next unless transfer.match_may_apply_kinds?

        Transfer.transaction(requires_new: true) { transfer.apply_kinds! }
      rescue ActiveRecord::RecordInvalid => e
        say "Skipped pending transfer #{transfer.id}: #{e.message}"
      end
    end
  end

  # Transfer#reject! and Family#update_transfer_match_confirmation! reset the
  # kinds again where needed.
  def down
  end
end
