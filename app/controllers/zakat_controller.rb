class ZakatController < ApplicationController
  include ZakatLocale

  def show
    @profile = Current.user.zakat_profile
    @madhab = params[:madhab].presence_in(Zakat::Profile::MADHABS)
    @what_if = Zakat::Calculator.clean_overrides(what_if_params)
    @result = Current.user.zakat_result(madhab: @madhab, overrides: @what_if)
    @comparison = comparison_results

    # Previews and what-if runs are not the user's answer, so they are not kept.
    if @madhab.nil? && @what_if.empty? && @result.status != :needs_price
      Zakat::Snapshot.record!(Current.user, @result)
    end
    @explanation = Zakat::Snapshot.latest_explanation_for(Current.user)
    @goal_accounts = goal_accounts if @madhab.nil? && @what_if.empty? && @result.remaining.amount.positive?

    @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t(".title"), nil ] ]
  end

  private
    # The other preset on the same records, for the side-by-side card.
    def comparison_results
      Zakat::Profile::MADHABS.to_h do |madhab|
        result = madhab == @result.madhab.to_s ? @result : Current.user.zakat_result(madhab: madhab, overrides: @what_if)
        [ madhab.to_sym, result ]
      end
    end

    def goal_accounts
      Account.accessible_by(Current.user).visible
             .where(accountable_type: Goal::FUNDABLE_ACCOUNT_TYPES).order(:name).to_a
    end

    def what_if_params
      return {} unless params[:what_if].respond_to?(:permit)

      params[:what_if].permit(:nisab_standard, :calendar, :long_debt_policy, :stocks_method,
                              :include_retirement, :extra_amount).to_h
    end
end
