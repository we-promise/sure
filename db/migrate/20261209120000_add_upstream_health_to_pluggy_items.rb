class AddUpstreamHealthToPluggyItems < ActiveRecord::Migration[8.1]
  def change
    add_column :pluggy_items, :consent_expires_at, :datetime
    add_column :pluggy_items, :upstream_updated_at, :datetime
  end
end
