class OnboardingsController < ApplicationController
  layout "wizard"

  before_action :set_user
  before_action :load_invitation

  def show
  end

  def preferences
  end

  def tools
  end

  def update_tools
    @user.save_onboarding_tools_and_ai(
      tools: tools_params[:onboarding_tools],
      other_tool: tools_params[:onboarding_other_tool],
      ai_mode: tools_params[:onboarding_ai_mode],
      rendered_ai_mode: tools_params[:rendered_ai_mode],
      household_shown: tools_params[:household_shown] == "1"
    )
    redirect_to after_setup_path
  rescue ActiveRecord::RecordInvalid
    redirect_to tools_onboarding_path, alert: @user.errors.full_messages.to_sentence
  end

  def skip
    user = nested_params(params, :user)
    family = nested_params(user, :family_attributes).permit(:country, :name, :moniker)
    skipped = @user.skip_onboarding!(
      country: family[:country],
      family_name: family[:name],
      moniker: family[:moniker],
      **user.permit(:first_name, :last_name).to_h.symbolize_keys
    )
    return redirect_to root_path unless skipped

    redirect_to after_setup_path, notice: t(".success", currency: @user.family.primary_currency_code)
  end

  def trial
  end

  private
    def after_setup_path
      self_hosted? ? root_path : trial_onboarding_path
    end

    # Text or a list where the form sends fields counts as nothing filled in, so a
    # malformed request still finishes setup.
    def nested_params(parent, key)
      parent[key].is_a?(ActionController::Parameters) ? parent[key] : ActionController::Parameters.new
    end

    def tools_params
      params.fetch(:user, {}).permit(:onboarding_other_tool, :onboarding_ai_mode, :rendered_ai_mode, :household_shown, onboarding_tools: [])
    end

    def set_user
      @user = Current.user
    end

    def load_invitation
      @invitation = Current.family.invitations.accepted.find_by(email: Current.user.email)
    end
end
