# Renders a provider's generic icon (`logo_icon`), or its initials (`logo_text`).
class ProviderLogo < ApplicationComponent
  # An inline onerror handler would be blocked by the Content-Security-Policy.
  REMOVE_ON_ERROR = { controller: "image-fallback", action: "error->image-fallback#remove" }.freeze

  def initialize(provider_key:, class_name: "w-8 h-8 rounded-full")
    @provider_key = provider_key
    @class_name = class_name
  end

  attr_reader :class_name

  def metadata
    @metadata ||= Provider::Metadata.for(@provider_key)
  end

  def fallback_icon
    metadata[:logo_icon]
  end

  def fallback_text
    metadata[:logo_text]
  end

  def fallback_color
    metadata[:logo_color]
  end

  def rounded?
    class_name.to_s.include?("rounded-full")
  end
end
