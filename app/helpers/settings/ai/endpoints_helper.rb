module Settings::Ai::EndpointsHelper
  # The preset picker's choices: each preset, with where it runs and how many models it brings,
  # then "Custom".
  def endpoint_preset_choices
    presets = Ai::Preset.all.each_value.map do |preset|
      details = [ t("settings.ai.locations.#{preset.fields.fetch("location", "cloud")}") ]
      details << t("settings.ai.endpoints.presets.models", count: preset.models.size) if preset.models.any?
      { key: preset.key, name: preset.name, description: details.join(" · ") }
    end
    presets << { key: "custom", name: t("settings.ai.endpoints.presets.custom"), description: t("settings.ai.endpoints.presets.custom_description") }
  end

  # A delete dialog's body, with what households lose (Ai::FamilyData.counts) when they lose any.
  def delete_body_with_family_loss(body, lost)
    return body if lost.none?

    loss = t("settings.ai.endpoints.family_loss", families: lost.families, keys: lost.keys, models: lost.models, entries: lost.entries)
    routes_off = t("settings.ai.endpoints.family_routes_off", count: lost.routes_off) if lost.routes_off.positive?
    [ body, loss, routes_off ].compact.join(" ")
  end
end
