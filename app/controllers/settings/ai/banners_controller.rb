# Dismisses the banner about AI features that stopped working, until the next sign-in: the session
# keeps the problems shown, so a new one still appears.
class Settings::Ai::BannersController < Settings::Ai::BaseController
  def destroy
    session[:dismissed_ai_problems] = helpers.stopped_ai_features(include_dismissed: true).map(&:problem_id)
    redirect_back_or_to root_path
  end
end
