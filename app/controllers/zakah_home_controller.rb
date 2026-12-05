# The Zakah nav entry's landing page: choose Zakat al-Mal or Zakat al-Fitr.
class ZakahHomeController < ApplicationController
  include ZakahFeatureGuardable

  def show
  end

  private
    def default_breadcrumbs
      [ [ t("breadcrumbs.home"), root_path ], [ t("breadcrumbs.zakah"), nil ] ]
    end
end
