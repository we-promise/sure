# The model lists on the settings pages, the server's and a household's alike. A form submits a whole
# list, indexed in order (RoutesController#update, FamilyRoutesController#update), so moving, removing
# or adding a model is a plain form post.
module Settings::Ai::RoutesHelper
  ENTRY_FIELDS = %w[ai_model_id prompt json_mode reasoning_effort context_window].freeze
  THINKING_LEVELS = %w[low medium high].freeze

  # One model in a list. `params` is what a saved list sends for it, `thinking` its choices, or nil for
  # a model that can't think.
  ModelRow = Data.define(:id, :name, :provider, :params, :thinking, :effort, :paused)

  # `item` is an AiRoute, or an AiModel that isn't listed yet.
  def server_model_row(item)
    entry, model = item.is_a?(AiRoute) ? [ item.attributes, item.ai_model ] : [ { "ai_model_id" => item.id }, item ]
    model_row(model, id: model.id, provider: model.ai_endpoint.name, params: entry.slice(*ENTRY_FIELDS).compact.transform_values(&:to_s),
              effort: entry["reasoning_effort"], paused: @paused.include?("#{model.ai_endpoint.name}/#{model.name}"))
  end

  # `item` is an AiFamilyRouteEntry, or a server or household model that isn't listed yet.
  def household_model_row(item)
    entry, model = item.is_a?(AiFamilyRouteEntry) ? [ item, item.model ] : [ nil, item ]
    token = "#{model.is_a?(AiFamilyModel) ? "own" : "model"}:#{model.id}"
    ours = model.is_a?(AiFamilyModel) || @credentials.key?(model.ai_endpoint_id)
    provider = ours ? t("settings.ai.model_list.on_our_key", name: model.ai_endpoint.name) : model.ai_endpoint.name
    model_row(model, id: token, provider:, params: { "model" => token }, effort: entry&.reasoning_effort, paused: false)
  end

  def rows_params(rows) = rows.each_with_index.to_h { |row, index| [ index.to_s, row.params ] }

  # The list with row `index` moved `by` places (-1 up, 1 down); unchanged past either end.
  def rows_moved(rows, index, by) = rows_params(Settings::Ai::RoutesHelper.moved(rows, index, by))

  def rows_without(rows, index) = rows_params(rows.reject.with_index { |_, i| i == index })

  def self.moved(list, index, by)
    target = index + by
    return list unless target.between?(0, list.size - 1)

    list.dup.tap { _1.insert(target, _1.delete_at(index)) }
  end

  # Models that can do `feature` and aren't listed yet.
  def route_candidates(models, feature, listed)
    models.select { |model| !(model.is_a?(AiModel) && model.ai_endpoint.agent?) && !listed.include?(model) && model.serves?(feature) }
  end

  # The rows a household can add to its list. On its key, its own copy of a model and the server's are
  # the same model at the same provider, so one is enough: its own, which has the prices it set.
  def household_candidate_rows(feature, entries)
    same = ->(row) { [ row.name, row.provider ] }
    listed = entries.map { same.(household_model_row(_1)) }
    route_candidates(@own_models + @models, feature, entries.map(&:model)).map { household_model_row(_1) }
                                                                         .uniq(&same).reject { listed.include?(same.(_1)) }
  end

  # A feature's name on the settings pages; a comparison's list is named after its feature.
  def feature_name(feature)
    name = t("ai.consent_rows.#{Ai::Routes.row_key(feature)}")
    Ai::Routes.fetch(feature)[:shadow_of] ? t("settings.ai.routes.comparison.name", feature: name) : name
  end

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
    turbo_stream.replace("models_#{feature}", partial: "settings/ai/routes/models", locals: { feature:, focus: })
  end

  def household_models_stream(feature, focus: nil)
    turbo_stream.replace("models_#{feature}", partial: "settings/ai/family_routes/models", locals: { feature:, focus: })
  end

  # The top of the feature's row on AI features, which names who gets its data.
  def feature_about_stream(feature)
    turbo_stream.replace("about_#{feature}", partial: "settings/ai/features/about", locals: { feature: })
  end

  def agents_stream(focus: nil)
    turbo_stream.replace("agents", partial: "settings/ai/server/agents", locals: { editable: true, focus: })
  end

  private
    def model_row(model, effort:, **attributes)
      ModelRow.new(name: model.name, thinking: (thinking_choices(model, effort) if model.capable?(:thinking)), effort:, **attributes)
    end
end
