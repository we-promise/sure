class Zakat::DebtInputsController < Zakat::BaseController
  before_action :require_non_guest!

  def update
    write_input(Zakat::InputWriter::DEBT_FIELDS) { |writer, attributes| writer.save_debt(params[:account_id], attributes) }
  end
end
