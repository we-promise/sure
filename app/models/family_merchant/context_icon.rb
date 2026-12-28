require "public_suffix"

class FamilyMerchant::ContextIcon
  def self.enabled?
    Rails.configuration.app_mode.self_hosted? && ENV["CONTEXT_DEV_API_KEY"].present? &&
      Setting.brand_fetch_client_id.blank? && shared_cache?
  end

  def self.shared_cache?
    Rails.cache.is_a?(ActiveSupport::Cache::RedisCacheStore)
  end

  def self.stored?(url)
    url.is_a?(String) && ContextMerchantIconClient::PNG_URL.match?(url)
  end

  def initialize(merchant)
    @merchant = merchant
  end

  def removable?
    self.class.stored?(@merchant[:logo_url]) && !@merchant.logo.attached?
  end

  def domain
    return if @merchant[:logo_url].present? || @merchant.logo.attached?

    # A website may include a private tenant, order path or email address.
    # Accept only a bare registrable domain, with optional scheme and www.
    website = @merchant.website_url.to_s
    return unless website.ascii_only? && website.bytesize <= 266

    host = website.downcase[%r{\A(?:https?://)?(?:www\.)?([a-z0-9.-]+)/?\z}, 1]
    return unless host && host.size <= 253 && host.split(".", -1).all? { |label| label.match?(/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/) }

    host if PublicSuffix.domain(host, default_rule: nil, ignore_private: true) == host
  end

  def apply(confirmed_domain)
    approved = domain
    return :unavailable unless approved && confirmed_domain == approved && self.class.enabled?

    # One shared BYOK quota, including simultaneous requests from different tabs.
    return :limited unless Rails.cache.write("merchant-context-icon", true, expires_in: 1.minute, unless_exist: true)

    family_id = @merchant.family_id
    version = @merchant.updated_at
    client = ContextMerchantIconClient.new
    url = client.fetch(approved, ENV.fetch("CONTEXT_DEV_API_KEY"))
    unless self.class.stored?(url)
      DebugLogEntry.capture(
        category: "provider", level: "warn", source: client.class.name, provider_key: "context_dev",
        family_id: family_id, message: "Merchant icon lookup failed", metadata: client.failure || {}
      )
      return :unavailable
    end

    @merchant.with_lock do
      next :unavailable unless @merchant.family_id == family_id && @merchant.updated_at == version &&
        self.class.enabled? && domain == approved

      @merchant.update!(logo_url: url)
      :success
    end
  end
end
