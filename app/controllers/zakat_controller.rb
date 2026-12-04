class ZakatController < ApplicationController
  def show
    @profile = Current.user.zakat_profile
    @madhab = params[:madhab].presence_in(Zakat::Profile::MADHABS)
    @what_if = Zakat::Calculator.clean_overrides(what_if_params)
    @result = Current.user.zakat_result(madhab: @madhab, overrides: @what_if)

    # Previews and what-if runs are not the user's answer, so they are not kept.
    if @madhab.nil? && @what_if.empty? && @result.status != :needs_price
      Zakat::Snapshot.record!(Current.user, @result)
    end
    @explanation = Zakat::Snapshot.latest_explanation_for(Current.user)

    @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t(".title"), nil ] ]
  end

  private
    def what_if_params
      return {} unless params[:what_if].respond_to?(:permit)

      params[:what_if].permit(:nisab_standard, :calendar, :long_debt_policy, :stocks_method,
                              :include_retirement, :extra_amount).to_h
    end
end
