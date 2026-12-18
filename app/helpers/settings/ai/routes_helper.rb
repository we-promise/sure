# A routes page form submits a feature's whole list, indexed in order (RoutesController#update),
# so moving, removing or adding an entry is a plain form post.
module Settings::Ai::RoutesHelper
  ENTRY_FIELDS = %w[ai_model_id prompt json_mode reasoning_effort context_window].freeze

  # The entries as indexed params: { "0" => { "ai_model_id" => ..., ... }, ... }.
  def route_list_params(entries)
    entries.each_with_index.to_h { |entry, index| [ index.to_s, entry_params(entry) ] }
  end

  # The list with entry `index` moved `by` places (-1 up, 1 down); unchanged past either end.
  def self.moved(list, index, by)
    target = index + by
    return list unless target.between?(0, list.size - 1)

    list.dup.tap { _1.insert(target, _1.delete_at(index)) }
  end

  def route_list_moved(entries, index, by) = route_list_params(Settings::Ai::RoutesHelper.moved(entries, index, by))

  def route_list_without(entries, index) = route_list_params(entries.reject.with_index { |_, i| i == index })

  # Models that can do `feature` and aren't listed yet.
  def route_candidates(models, feature, entries)
    listed = entries.map(&:ai_model_id)
    models.select { |model| !listed.include?(model.id) && model.serves?(feature) }
  end

  # What a feature needs, as the page says it ("tools and streaming"; a categorize entry generates
  # or judges).
  # A feature's name on the routes page; a shadow route is named after its primary's row.
  def route_title(feature)
    name = t("ai.consent_rows.#{Ai::Routes.row_key(feature)}")
    Ai::Routes.fetch(feature)[:shadow_of] ? t("settings.ai.routes.index.shadow_title", feature: name) : name
  end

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
