class Zakat::AssetInputsController < Zakat::BaseController
  before_action :require_non_guest!

  def update
    write_input(Zakat::InputWriter::ASSET_FIELDS) { |writer, attributes| writer.save_asset(params[:account_id], attributes) }
  end
end
