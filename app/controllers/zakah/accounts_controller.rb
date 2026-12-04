class Zakah::AccountsController < ApplicationController
  include ZakahFeatureGuardable

  def edit
  end

  # Saves nothing yet; each form permits only its own columns.
  def update
    redirect_to zakah_path
  end
end
