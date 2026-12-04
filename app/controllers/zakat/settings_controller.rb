# The setup step and settings page: madhab, rule overrides, numeric
# parameters, hawl start override and the category/tag that marks payments.
#
# Each user has their own profile. Picking a madhab (here or "Use this madhab"
# on the lens) is an explicit choice; skipping setup saves Contemporary as a
# fallback that is not treated as a choice. Changing madhab keeps any rule the
# user overrode; clearing overrides is a separate, confirmed action.
class Zakat::SettingsController < Zakat::BaseController
  def show
    @profile_record = ZakatProfile.for_user(Current.user) || ZakatProfile.new(user: Current.user)
    @onboarding = params[:onboarding].present? || @profile_record.new_record?
    @rulebook = Zakat::Rulebook.instance
    @dataset = Zakat::Dataset.new(user: Current.user)
    @accounts = @dataset.accounts
    @categories = Current.family.categories.alphabetically
    @tags = Current.family.tags.alphabetically
    @breadcrumbs = [ [ t("zakat.show.title"), zakat_path ], [ t("zakat.settings.title"), nil ] ]
  end

  def update
    return skip_setup if params[:skip].present?
    return reset_overrides if params[:reset_overrides].present?

    @profile_record = ZakatProfile.for_user(Current.user) || ZakatProfile.new(user: Current.user)
    first_time = @profile_record.new_record?
    @profile_record.assign_attributes(profile_params)
    @profile_record.madhab_source = "explicit" if profile_params.key?(:madhab)
    @profile_record.onboarded_at ||= Time.current

    if save_profile(@profile_record)
      ZakatMetalPricesSyncJob.perform_later(Current.family.primary_currency_code, backfill: true) if first_time
      redirect_to zakat_path, notice: t(".saved")
    else
      redirect_to zakat_settings_path, alert: @profile_record.errors.full_messages.to_sentence
    end
  end

  private
    def skip_setup
      profile = ZakatProfile.for_user(Current.user)
      if profile.nil?
        profile = ZakatProfile.new(user: Current.user, madhab: Zakat::Profile::DEFAULT_MADHAB,
                                   madhab_source: "skipped_default", onboarded_at: Time.current)
        save_profile(profile)
      end
      redirect_to zakat_path, notice: t(".skipped")
    end

    def reset_overrides
      profile = ZakatProfile.for_user(Current.user)
      profile&.update!(overrides: {}, param_overrides: {})
      redirect_to zakat_settings_path, notice: t(".overrides_reset")
    end

    # Two first visits at once (two tabs) race to create the one profile a user
    # may have; the unique index on user_id lets the loser reuse the winner's.
    def save_profile(record)
      record.save
    rescue ActiveRecord::RecordNotUnique
      existing = ZakatProfile.for_user(Current.user)
      existing.assign_attributes(record.attributes.slice("madhab", "madhab_source", "overrides", "param_overrides",
                                                          "hawl_start_override", "payment_category_id", "payment_tag_id"))
      @profile_record = existing
      existing.save
    end

    def profile_params
      @profile_params ||= begin
        permitted = params.require(:zakat_profile).permit(
          :madhab, :hawl_start_override, :payment_category_id, :payment_tag_id,
          overrides: Zakat::Rulebook.instance.topic_keys,
          param_overrides: Zakat::Profile::NUMERIC_PARAMS
        )
        # A partial submit (adopting a madhab from the lens) leaves the rest alone.
        permitted[:overrides] = permitted[:overrides].to_h.compact_blank if permitted.key?(:overrides)
        permitted[:param_overrides] = permitted[:param_overrides].to_h.compact_blank if permitted.key?(:param_overrides)
        %i[payment_category_id payment_tag_id hawl_start_override].each do |key|
          permitted[key] = nil if permitted.key?(key) && permitted[key].blank?
        end
        permitted
      end
    end
end
