# frozen_string_literal: true

class Api::V1::ProviderConnectionsController < Api::V1::BaseController
  api_key_area :connections

  before_action :ensure_read_scope

  def index
    @provider_connections = ProviderConnectionStatus.for_family(current_resource_owner.family, user: current_resource_owner)
    render :index
  rescue StandardError => e
    Rails.logger.error "ProviderConnectionsController#index error: #{e.message}"
    e.backtrace&.each { |line| Rails.logger.error line }

    render_json({
      error: "internal_server_error",
      message: "An unexpected error occurred"
    }, status: :internal_server_error)
  end
end
