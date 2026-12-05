# Shared by the Zakat al-Fitr pages: the same gates as Zakat al-Mal, and the
# user's Fitr setting. Records are always looked up through Current.user, so
# another user's id is a 404.
class Fitr::BaseController < ApplicationController
  include ZakahFeatureGuardable

  private
    # The saved setting, or an unsaved blank one; never saved from here.
    def fitr_setting
      @fitr_setting ||= Current.user.fitr_setting || FitrSetting.new(user: Current.user)
    end
end
