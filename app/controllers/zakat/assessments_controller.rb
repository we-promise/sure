class Zakat::AssessmentsController < Zakat::BaseController
  def show
    @date = assessment_date(params[:date])
    input = Zakat::AssessmentReader.new(user: Current.user, requested_date: @date).call
    @assessment = Zakat::Presenter.new(user: Current.user, input: input, result: Zakat::Engine.new.call(input))
  end
end
