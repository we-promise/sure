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
      rendered_ai_mode: tools_params[:rendered_ai_mode]
    )
    redirect_to after_setup_path
  rescue ActiveRecord::RecordInvalid
    redirect_to tools_onboarding_path, alert: @user.errors.full_messages.to_sentence
  end

  def skip
    family = skip_params[:family_attributes] || {}
    skipped = @user.skip_onboarding!(
      country: family[:country],
      family_name: family[:name],
      moniker: family[:moniker],
      first_name: skip_params[:first_name],
      last_name: skip_params[:last_name]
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

    def skip_params
      params.permit(user: [ :first_name, :last_name, { family_attributes: %i[country name moniker] } ])[:user] || {}
    end

    def tools_params
      params.fetch(:user, {}).permit(:onboarding_other_tool, :onboarding_ai_mode, :rendered_ai_mode, onboarding_tools: [])
    end

    def set_user
      @user = Current.user
    end

    def load_invitation
      @invitation = Current.family.invitations.accepted.find_by(email: Current.user.email)
    end
end
