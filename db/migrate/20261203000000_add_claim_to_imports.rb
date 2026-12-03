# What an importing claim is for: "read" (a PDF's AI reading) or "publish". Stop may end a
# reading, never a publish that is committing rows.
class AddClaimToImports < ActiveRecord::Migration[8.1]
  def change
    add_column :imports, :claim, :string
  end
end
