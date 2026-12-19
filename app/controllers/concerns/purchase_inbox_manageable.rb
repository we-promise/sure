# The order mailbox serves the whole instance, so its settings are for the instance's settings
# managers, and they reach every user it can route emails to.
module PurchaseInboxManageable
  extend ActiveSupport::Concern

  private
    def manageable_users
      Current.user.super_admin? ? User.all : Current.family.users
    end

    def ensure_instance_settings_manager
      return if Current.user.admin? && Current.user.manages_instance_settings?

      redirect_to settings_profile_path, alert: t("settings.purchase_inboxes.not_authorized")
    end
end
