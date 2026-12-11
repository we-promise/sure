# frozen_string_literal: true

# PreviewDeleteCategory — shows what delete_category would change, without
# changing anything, and issues the preview_token delete_category requires
# (see DeleteCategorySupport and PreviewToken).
class Assistant::Function::PreviewDeleteCategory < Assistant::Function
  include Assistant::Function::DeleteCategorySupport

  annotate :read_only

  class << self
    def name
      "preview_delete_category"
    end

    def description
      <<~INSTRUCTIONS
        Shows what delete_category would change, without changing anything:
        the category, how many transactions it holds and where they would go
        (replacement_id, or uncategorized), the subcategories that would become
        top-level, the budget allocations removed and the recurring bills left
        uncategorized. Returns that preview and the preview_token
        delete_category requires. Show the preview to the user before asking
        them to confirm.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(required: %w[id], properties: category_properties)
  end

  def call(params = {})
    subject = category_to_delete(params)
    return subject if subject.is_a?(Hash)

    preview_result(subject.first, preview(*subject), for_tool: Assistant::Function::DeleteCategory.name)
  end
end
