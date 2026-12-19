# DeleteCategory — deletes a category, moving its transactions to a
# replacement or leaving them uncategorized. It deletes only with the
# preview_token from preview_delete_category (see DeleteCategorySupport and
# PreviewToken).
class Assistant::Function::DeleteCategory < Assistant::Function
  include Assistant::Function::DeleteCategorySupport

  annotate :destructive, idempotent: true

  class << self
    def name
      "delete_category"
    end

    def description
      <<~INSTRUCTIONS
        Deletes a category from the user's family. This cannot be undone.

        Use get_categories first to find the category id. Transactions in the deleted category
        are moved to replacement_id when given, otherwise they become uncategorized. Subcategories
        of a deleted top-level category are kept and become top-level categories. Budget
        allocations for the deleted category are removed.

        Requires preview_token from preview_delete_category with the same id
        and replacement_id. Show the user that preview and call this only once
        they confirm. The token expires after
        #{Assistant::Function::PreviewToken::PREVIEW_TOKEN_TTL.inspect}; if any of it changed since the preview,
        nothing is deleted and a fresh preview with a new token is returned.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[id preview_token],
      properties: {
        **category_properties,
        preview_token: preview_token_property(Assistant::Function::PreviewDeleteCategory.name)
      }
    )
  end

  def call(params = {})
    confirm_with_preview(
      params,
      preview_tool: Assistant::Function::PreviewDeleteCategory.name,
      resolve: -> { category_to_delete(params) },
      preview: method(:preview),
      lock: method(:lock_categories)
    ) do |_preview, category, replacement|
      name = category.name_with_parent
      category.replace_and_destroy!(replacement)

      message = "Category '#{name}' deleted."
      message += " Its transactions were moved to '#{replacement.reload.name_with_parent}'." if replacement
      { success: true, deleted: true, id: category.id, replacement_id: replacement&.id, message: message }
    end
  end

  private
    # The category and its replacement, in id order so two deletions that
    # replace each other's category wait instead of deadlocking. A row deleted
    # since the lookup is simply not locked; resolving again refuses it.
    def lock_categories(category, replacement)
      Category.where(id: [ category.id, replacement&.id ].compact).order(:id).lock.load
    end
end
