class ZakatController < ApplicationController
  def show
    @profile = Current.user.zakat_profile
    @madhab = params[:madhab].presence_in(Zakat::Profile::MADHABS)
    @result = Current.user.zakat_result(madhab: @madhab)

    # Previews of the other preset are not the user's answer, so they are not kept.
    Zakat::Snapshot.record!(Current.user, @result) if @madhab.nil? && @result.status != :needs_price
    @explanation = Zakat::Snapshot.latest_explanation_for(Current.user)

    @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t(".title"), nil ] ]
  end
end
