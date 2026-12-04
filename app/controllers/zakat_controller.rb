class ZakatController < ApplicationController
  def show
    @profile = Current.user.zakat_profile
    @madhab = params[:madhab].presence_in(Zakat::Profile::MADHABS)
    @result = Current.user.zakat_result(madhab: @madhab)
    @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t(".title"), nil ] ]
  end
end
