# "Ask about zakat": answers a question with the rules that cover it, their
# text and their sources. It searches the rules registry; it does not compose
# answers of its own.
class Zakat::QuestionsController < ApplicationController
  include ZakatLocale

  def show
    @query = params[:q].to_s.strip.first(300)
    @rules = @query.present? ? Zakat::RuleSearch.new(@query).results : []
    @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t("zakat.show.title"), zakat_path ], [ t(".title"), nil ] ]
  end
end
