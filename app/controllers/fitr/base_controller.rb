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

    # Home > Zakah > Zakat al-Fitr, then the page's own trail.
    def default_breadcrumbs
      [
        [ t("breadcrumbs.home"), root_path ],
        [ t("breadcrumbs.zakah"), zakah_home_path ],
        [ t("fitr.nav.label"), fitr_root_path ],
        *fitr_breadcrumbs
      ]
    end

    def fitr_breadcrumbs = []

    # History > the season, for the pages that belong to one season.
    def season_breadcrumbs(season)
      [ [ t("fitr.nav.history"), fitr_seasons_path ], [ t("fitr.hijri_year", year: season.hijri_year), fitr_season_path(season) ] ]
    end
end
