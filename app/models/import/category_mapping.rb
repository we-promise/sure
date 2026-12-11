class Import::CategoryMapping < Import::Mapping
  class << self
    def mappables_by_key(import)
      unique_values = if import.is_a?(QifImport)
        import.row_categories
      else
        import.rows.map(&:category).uniq
      end

      # For hierarchical QIF keys like "Home:Home Improvement", look up the child
      # name ("Home Improvement") since category names are unique per family.
      lookup_names = unique_values.map { |v| leaf_category_name(v) }
      categories = import.family.categories.where(name: lookup_names).index_by(&:name)

      unique_values.index_with { |value| categories[leaf_category_name(value)] }
    end

    private

      # Returns the leaf (child) name for a potentially hierarchical key.
      # "Home:Home Improvement" → "Home Improvement"
      # "Fees & Charges"        → "Fees & Charges"
      def leaf_category_name(key)
        return "" if key.blank?

        parts = key.to_s.split(":", 2)
        parts.length == 2 ? parts[1].strip : key
      end
  end

  def selectable_values
    family_categories = Category::Group.select_options(import.family.categories)

    unless key.blank?
      family_categories.unshift [ "Add as new category", CREATE_NEW_KEY ]
    end

    family_categories
  end

  def requires_selection?
    false
  end

  def values_count
    import.rows.where(category: key).count
  end

  def mappable_class
    Category
  end

  def create_mappable!
    return unless creatable?

    parts = key.split(":").map(&:strip).reject(&:blank?)

    if parts.length > 1
      parent = nil
      parts.each do |name|
        parent = find_or_create_category!(name, parent: parent)
      end
      self.mappable = parent
    else
      self.mappable = find_or_create_category!(key)
    end

    save!
  end

  private
    def find_or_create_category!(name, parent: nil)
      category = matching_category(name, parent:)
      return category if category

      import.family.categories.create!(name: name, parent: parent) do |cat|
        cat.color = Category::COLORS.sample
        cat.lucide_icon = Category.suggested_icon(name)
      end
    rescue ActiveRecord::RecordNotUnique
      matching_category(name, parent:) || raise
    rescue ActiveRecord::RecordInvalid => error
      raise unless error.record.is_a?(Category) && error.record.errors.of_kind?(:name, :taken)

      matching_category(name, parent:) || raise
    end

    def matching_category(name, parent:)
      categories = import.family.categories
      categories.find_by(name: name, parent_id: parent&.id) || categories.find_by(name: name)
    end
end
