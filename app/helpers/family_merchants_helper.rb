module FamilyMerchantsHelper
  def context_icon_action(merchant)
    return unless self_hosted?

    stored = FamilyMerchant::ContextIcon.stored?(merchant[:logo_url])
    return unless stored || FamilyMerchant::ContextIcon.enabled?

    unless defined?(@can_manage_context_icons)
      @can_manage_context_icons = Current.user.manages_instance_settings?
    end
    return unless @can_manage_context_icons
    return :remove if stored

    :find if FamilyMerchant::ContextIcon.new(merchant).domain
  end
end
