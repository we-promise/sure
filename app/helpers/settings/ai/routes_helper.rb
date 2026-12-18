# A routes page form submits a feature's whole list, indexed in order (RoutesController#update),
# so moving, removing or adding an entry is a plain form post.
module Settings::Ai::RoutesHelper
  ENTRY_FIELDS = %w[ai_model_id prompt json_mode reasoning_effort context_window].freeze

  # The entries as indexed params: { "0" => { "ai_model_id" => ..., ... }, ... }.
  def route_list_params(entries)
    entries.each_with_index.to_h { |entry, index| [ index.to_s, entry_params(entry) ] }
  end

  # The list with entry `index` moved `by` places (-1 up, 1 down).
  def route_list_moved(entries, index, by)
    list = entries.dup
    list.insert(index + by, list.delete_at(index))
    route_list_params(list)
  end

  def route_list_without(entries, index) = route_list_params(entries.reject.with_index { |_, i| i == index })

  # Models that can do `feature` and aren't listed yet.
  def route_candidates(models, feature, entries)
    listed = entries.map(&:ai_model_id)
    models.select { |model| !listed.include?(model.id) && model.serves?(feature) }
  end

  # What a feature needs, as the page says it ("tools and streaming"; a categorize entry generates
  # or judges).
  def route_needs(feature)
    needs = Ai::Routes.needs_for(feature)
    name = ->(list) { list.map { t("settings.ai.capabilities.#{_1}").downcase }.to_sentence }
    return name.(needs) unless needs.is_a?(Hash)

    needs.map { |part, list| t("settings.ai.routes.needs_part.#{part}", needs: name.(list)) }.join("; ")
  end

  private
    def entry_params(entry)
      values = entry.respond_to?(:attributes) ? entry.attributes : entry.to_h.stringify_keys
      values.slice(*ENTRY_FIELDS).compact.transform_values(&:to_s)
    end
end
