# frozen_string_literal: true

# What preview_delete_category shows and delete_category changes: both resolve
# the category and its replacement the same way and build the same preview,
# which the token binds.
module Assistant::Function::DeleteCategorySupport
  include Assistant::Function::PreviewToken

  private
    def category_properties
      {
        id: {
          type: "string",
          description: "ID of the category to delete (use get_categories to find it)"
        },
        replacement_id: {
          type: "string",
          description: "ID of a category to move the deleted category's transactions to (optional). Transactions become uncategorized if omitted."
        }
      }
    end

    # [category, replacement] (replacement nil to uncategorize), or an error
    # hash: not_found, replacement_not_found or invalid_replacement.
    def category_to_delete(params)
      category = find_category(params["id"])
      return error("not_found", "Category with id '#{params["id"]}' not found.") unless category

      replacement = nil
      # Only an omitted or null replacement_id uncategorizes the transactions; any
      # other value, blank included, must be the id of a category in the family.
      unless params["replacement_id"].nil?
        replacement = find_category(params["replacement_id"])
        return error("replacement_not_found", "Replacement category with id '#{params["replacement_id"]}' not found.") unless replacement
        return error("invalid_replacement", "A category cannot replace itself.") if replacement == category
      end

      [ category, replacement ]
    end

    # What deleting the category would change; the token is bound to it. The
    # counts cover the whole family, as the deletion does; bills are named
    # only where the user can open their accounts.
    def preview(category, replacement)
      # The recurring_transactions foreign key nullifies their category, even
      # with a replacement.
      bills = family.recurring_transactions.where(category_id: category.id)
      {
        category: { id: category.id, name: category.name_with_parent },
        transaction_count: category.transactions.count,
        replacement: replacement && { id: replacement.id, name: replacement.name_with_parent },
        subcategories: category.subcategories.order(:name).pluck(:name),
        budget_allocations: category.budget_categories.count,
        uncategorized_bill_count: bills.count,
        uncategorized_bills: bills.accessible_by(user).includes(:merchant).order(:id).map { |bill| { id: bill.id, name: bill.display_name } }
      }
    end

    def find_category(id)
      family.categories.find_by(id: id) if valid_uuid?(id)
    end

    def error(key, message)
      { success: false, error: key, message: message }
    end
end
