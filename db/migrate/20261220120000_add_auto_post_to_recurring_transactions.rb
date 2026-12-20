class AddAutoPostToRecurringTransactions < ActiveRecord::Migration[8.1]
  def change
    add_column :recurring_transactions, :auto_post, :boolean, default: false, null: false
    add_column :recurring_transactions, :auto_post_from, :date
    add_column :recurring_transactions, :auto_post_enabled_at, :datetime

    reversible do |direction|
      direction.up do
        replace_source_constraint("'auto_matched', 'user_confirmed', 'user_created', 'auto_posted'")
      end

      direction.down do
        # user_created, not auto_matched: the Matcher repairs and releases its
        # own rows, and a posted payment must stay settled as it is.
        execute "UPDATE recurring_allocations SET source = 'user_created' WHERE source = 'auto_posted'"
        replace_source_constraint("'auto_matched', 'user_confirmed', 'user_created'")
      end
    end
  end

  private
    def replace_source_constraint(sources)
      remove_check_constraint :recurring_allocations, name: "chk_recurring_allocations_source"
      add_check_constraint :recurring_allocations, "source IN (#{sources})", name: "chk_recurring_allocations_source"
    end
end
