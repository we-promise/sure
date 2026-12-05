class Zakat::ProfilesController < Zakat::BaseController
  before_action :require_non_guest!

  def edit
    @date = assessment_date(params[:date])
    profile = Zakat::Profile.find_by(user: Current.user)
    @revision = profile&.input_revision || 0
    @settings = profile&.date_inputs&.find_by(as_of: @date) || Zakat::DateInput.new(as_of: @date,
      currency: (@date == Date.current ? profile&.reporting_currency : nil) || Current.family.currency)
  end

  def update
    write_input(Zakat::InputWriter::DATE_FIELDS) { |writer, attributes| writer.save_date(attributes) }
  end
end
