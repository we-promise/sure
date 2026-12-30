# The import wizard's steps change an import before it is published. Guests
# may only change their own kind of import, and only before publishing. No one
# may change an import once publishing has claimed it, or one whose
# configuration is locked.
module ImportGuestGuardable
  extend ActiveSupport::Concern

  private
    def require_import_editable!
      return require_non_guest! unless @import.editable_by?(Current.user)
      return redirect_to(import_path(@import), alert: t("imports.publish_locked")) if @import.publish_claimed?

      redirect_to import_path(@import), alert: t("imports.configuration_locked") if @import.configuration_locked?
    end
end
