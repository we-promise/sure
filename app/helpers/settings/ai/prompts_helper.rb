module Settings::Ai::PromptsHelper
  # A version's name; Automatic also says which one it picked.
  def ai_prompt_version_name(key, version)
    name = t("settings.ai.prompts.versions.#{version}")
    return name unless version == "automatic" && Current.family.ai_prompt_versions(key).many? { _1 != "own" }

    folder = Current.family.ai_prompt_folder(key, version:)
    picked = Ai::Prompt.version_of(folder)
    t("settings.ai.prompts.automatic_picked", version: picked ? t("settings.ai.prompts.versions.#{picked}") : folder)
  end
end
