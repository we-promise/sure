# Turns AI off, or back on, for one member or guest of the admin's own family.
class Settings::Ai::MembersController < Settings::Ai::BaseController
  def update
    member = Current.family.ai_switchable_members.find(params[:id])
    allowed = params.require(:user).permit(:ai_allowed)[:ai_allowed] == "1"
    member.update!(ai_allowed: allowed)
    redirect_to settings_ai_features_path(anchor: "members"), notice: t(allowed ? ".allowed" : ".blocked", name: member.display_name)
  end
end
