# A form submits a whole list, indexed in order (RoutesController#update), so moving, removing or
# adding an entry is a plain form post.
module Settings::Ai::RoutesHelper
  ENTRY_FIELDS = %w[ai_model_id prompt json_mode reasoning_effort context_window].freeze
  THINKING_LEVELS = %w[low medium high].freeze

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

  def route_list_with(entries, model) = route_list_params(entries).merge(entries.size.to_s => { "ai_model_id" => model.id })

  # Models that can do `feature` and aren't listed yet.
  def route_candidates(models, feature, entries)
    listed = entries.map(&:ai_model_id)
    models.select { |model| !model.ai_endpoint.agent? && !listed.include?(model.id) && model.serves?(feature) }
  end

  def feature_name(feature) = t("ai.consent_rows.#{Ai::Routes.row_key(feature)}")

  # [label, value] for the Thinking menu: the model's default, Off, then the levels RubyLLM lists for
  # the model, or the usual three. Off is separate because some models turn thinking off with a toggle
  # or a token budget. The saved level is always shown.
  def thinking_choices(model, current)
    known = Ai::ModelRegistry.thinking_for(model.ai_endpoint, model.name)
    levels = (known && known[:efforts].presence || THINKING_LEVELS) - [ "none" ]
    levels = [ "none", *levels ] if known.nil? || known[:off]
    levels |= [ current ] if current.present?
    [ [ t("settings.ai.thinking.default"), "" ], *levels.map { [ t("settings.ai.thinking.#{_1}", default: _1.humanize), _1 ] } ]
  end

  # Turbo Streams that redraw one feature's models, and the server's agents, in place.
  def feature_models_stream(feature, focus: nil)
    turbo_stream.replace(feature, partial: "settings/ai/routes/feature", locals: { feature:, editable: true, focus: })
  end

  def agents_stream
    turbo_stream.replace("agents", partial: "settings/ai/server/agents", locals: { editable: true, focus: nil })
  end

  private
    def entry_params(entry)
      values = entry.respond_to?(:attributes) ? entry.attributes : entry.to_h.stringify_keys
      values.slice(*ENTRY_FIELDS).compact.transform_values(&:to_s)
    end
end
