module Settings::Ai::CategorizationsHelper
  # The shadow panel's raw materials: how many the routes disagree, the agreement
  # rate, the five most recent disagreements and their category names by id
  # (Ai::Comparison#category_name).
  def categorization_shadow_summary(family)
    comparisons = family.categorization_comparisons
    disagreements = comparisons.disagreements.order(created_at: :desc).limit(5).to_a
    sampled, agreement = comparisons.sample_and_agreement
    {
      sampled:,
      agreement:,
      disagreements:,
      names: Ai::Comparison.category_names(disagreements, family)
    }
  end
end
