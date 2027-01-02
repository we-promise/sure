# frozen_string_literal: true

class Api::V1::FamilySettingsController < Api::V1::BaseController
  api_key_area :connections

  before_action :ensure_read_scope

  def show
    @family = current_resource_owner.family
  end
end
