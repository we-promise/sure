module Settings::Ai::EndpointsHelper
  # One row of the provider picker. `search` is what typing matches: the name, the models it brings
  # and other words for it.
  PresetChoice = Data.define(:key, :name, :description, :search, :added)

  # For Documents, only the providers that can keep documents or bring an embedding model, and the
  # ones whose models you choose.
  def endpoint_preset_choices(documents: false)
    added = AiEndpoint.distinct.pluck(:preset).compact
    presets = Ai::Preset.all.values
    presets = presets.select { serves_documents?(_1) } if documents
    presets.sort_by { _1.name.downcase }.map do |preset|
      own_server = t("settings.ai.endpoints.presets.own_server")
      description = [ (own_server if preset.local? && !preset.agent?), preset_abilities(preset) ].compact.join(" · ")
      search = [ preset.name, *preset.models.map { _1["name"] }, *preset.search_terms, (own_server if preset.local?),
                 (t("settings.ai.endpoints.presets.agent") if preset.agent?) ].compact.join(" ")
      PresetChoice.new(key: preset.key, name: preset.name, description:, search:, added: added.include?(preset.key.to_s))
    end
  end

  # A custom provider's form is where Jev is chosen, so its tip covers Jev too.
  def endpoint_address_tip(endpoint)
    preset = endpoint.preset_config
    optional = preset ? !preset.local? : endpoint.persisted? && endpoint.protocol == "anthropic"
    tips = [ t("settings.ai.endpoints.form.#{optional ? :base_url_blank_info : :base_url_info}") ]
    tips << t("settings.ai.endpoints.form.base_url_jev_info") if endpoint.protocol == "jev" || (endpoint.new_record? && endpoint.preset.nil? && !endpoint.agent?)
    tips.join(" ")
  end

  # "Chat, categories and PDF import": the features named, as a list in a sentence.
  def ability_list(features) = features.map { t("settings.ai.abilities.#{_1}") }.to_sentence.upcase_first

  # A page of its own, or a dialog when it was opened over another page.
  def ai_page_or_dialog(title, &)
    body = capture(&)
    unless ai_dialog?
      content_for :page_title, title
      return body
    end

    render DS::Dialog.new do |dialog|
      dialog.with_header(title:)
      dialog.with_body { tag.div(safe_join([ ai_dialog_flash, body ].compact), class: "space-y-6") }
    end
  end

  def ai_page_section(&) = ai_dialog? ? tag.div(capture(&), class: "space-y-4") : settings_section(&)

  def ai_dialog? = turbo_frame_request_id == "modal"

  # The page features, their comparisons and Documents whose list has one of `endpoint`'s models.
  def features_using(endpoint)
    (Ai::Routes::PAGE_FEATURES + Ai::Routes::SHADOW_FEATURES + %i[embed]).select { |feature| Ai::Config.current.routes_for(feature).any? { _1.endpoint.name == endpoint.name_was } }
  end

  def endpoint_use(endpoint)
    features = features_using(endpoint)
    return t("settings.ai.endpoints.show.unused") if features.empty?

    t("settings.ai.endpoints.show.used_by", features: features.map { feature_name(_1) }.to_sentence)
  end

  # Where data sent to `endpoint` goes: "openai, an outside service".
  def endpoint_place(endpoint)
    t("settings.ai.places.#{endpoint.location}", name: endpoint.name)
  end

  # A delete dialog's body, with what households lose (Ai::FamilyData.counts) when they lose any.
  def delete_body_with_family_loss(body, lost)
    return body if lost.none?

    loss = t("settings.ai.endpoints.family_loss", families: lost.families, keys: lost.keys, models: lost.models, entries: lost.entries)
    routes_off = t("settings.ai.endpoints.family_routes_off", count: lost.routes_off) if lost.routes_off.positive?
    [ body, loss, routes_off ].compact.join(" ")
  end

  private
    # The page's own notices are behind the dialog.
    def ai_dialog_flash
      return render("settings/ai/problem", text: flash[:alert]) if flash[:alert]

      tag.p(flash[:notice], class: "text-sm text-secondary", role: "status") if flash[:notice]
    end

    def serves_documents?(preset)
      return false if preset.agent? || preset.fields["protocol"] != "compatible"

      preset.model_entries.empty? || preset.model_entries.any? { Array(_1["capabilities"]).include?("embedding") }
    end

    def preset_abilities(preset)
      return t("settings.ai.endpoints.presets.agent") if preset.agent?

      features = preset.model_entries.flat_map { Ai::ModelList::Entry.new(name: _1["name"], attributes: _1).features }.uniq
      order = Ai::Routes::PAGE_FEATURES + %i[embed]
      return t("settings.ai.endpoints.presets.choose_model") if features.empty?

      features == %i[categorize] ? t("settings.ai.endpoints.presets.categories_only") : ability_list(order & features)
    end
end
