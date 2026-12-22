# Entries are recorded on a calendar day, and that is all the ledger needs for
# balances, budgets and reports. Some sources also know the wall-clock time of
# the movement (a manual entry, a CSV row, a provider payload), and throwing it
# away scrambles the order of same-day transactions and trades.
#
# `time` is best effort: nullable, and never treated as the moment the money
# actually moved. `date` stays authoritative for accounting; `time` only breaks
# ties when ordering entries that share a date.
class AddTimeToEntries < ActiveRecord::Migration[8.1]
  def change
    add_column :entries, :time, :time
  end
end
