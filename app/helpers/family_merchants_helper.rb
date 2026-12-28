module FamilyMerchantsHelper
  def context_icon_action(merchant)
    return unless self_hosted?

    icon = FamilyMerchant::ContextIcon.new(merchant)
    removable = icon.removable?
    return unless removable || FamilyMerchant::ContextIcon.enabled?

    unless defined?(@can_manage_context_icons)
      @can_manage_context_icons = Current.user.manages_instance_settings?
    end
    return unless @can_manage_context_icons
    return :remove if removable

    :find if icon.domain
  end
end
