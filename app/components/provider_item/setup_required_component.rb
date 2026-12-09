# frozen_string_literal: true

# The dialog shown when a provider has no credentialed connection to list
# accounts from.
# Messages come from the provider's own `<key>_items.setup_required.*` keys. A
# provider whose dialog words things differently passes its own `title:`, `heading:`,
# `description:`, `steps_title:`, `steps:` and `link_text:`, and may point the
# link somewhere more precise than the settings page with `href:`.
class ProviderItem::SetupRequiredComponent < ApplicationComponent
  STEPS = %w[open_settings_html find_section_html enter_token return_to_link].freeze

  attr_reader :provider_key

  def initialize(provider_key:, title: nil, heading: nil, description: nil, steps_title: nil, steps: nil, link_text: nil, href: nil)
    @provider_key = provider_key
    @title = title
    @heading = heading
    @description = description
    @steps_title = steps_title
    @steps = steps
    @link_text = link_text
    @href = href
  end

  def title
    @title || dialog_t("title")
  end

  def heading
    @heading || dialog_t("heading")
  end

  def description
    @description || dialog_t("description")
  end

  def steps_title
    @steps_title || dialog_t("setup_steps")
  end

  def steps
    @steps || STEPS.map { |step| dialog_t("steps.#{step}") }
  end

  def link_text
    @link_text || dialog_t("settings_link")
  end

  def href
    @href || helpers.settings_providers_path
  end

  def dialog_t(key, **options)
    t("#{provider_key}_items.setup_required.#{key}", **options)
  end
end
