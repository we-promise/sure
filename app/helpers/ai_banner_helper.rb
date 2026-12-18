module AiBannerHelper
  # The household's AI features that worked and stopped, for a family admin, less the ones they
  # dismissed since signing in.
  def stopped_ai_features(include_dismissed: false)
    return [] unless Current.user&.admin? && Current.family

    stopped = Ai::FeatureStatus.for_family(Current.family, user: Current.user).values.select(&:stopped?)
    return stopped if include_dismissed

    dismissed = Array(session[:dismissed_ai_problems])
    stopped.reject { dismissed.include?(_1.problem_id) }
  end
end
