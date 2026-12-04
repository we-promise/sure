# Shared helpers for the read-only zakat tools. They compute exactly what the
# zakat page shows for this user, so the assistant and the page never disagree.
module Assistant::Function::ZakatSupport
  private
    def saved_zakat_profile
      @saved_zakat_profile ||= ZakatProfile.find_by(user: user)&.to_profile || Zakat::Profile.new(madhab: Zakat::Profile::DEFAULT_MADHAB)
    end

    # The saved profile, or another madhab's defaults when one is asked for.
    def zakat_profile_for(madhab)
      return saved_zakat_profile if madhab.blank? || madhab.to_s == saved_zakat_profile.madhab
      raise ArgumentError, "Unknown madhab #{madhab}" unless Zakat::Profile::MADHABS.include?(madhab.to_s)

      Zakat::Profile.new(madhab: madhab)
    end

    def zakat_dataset(as_of)
      Zakat::Dataset.new(user: user, as_of: zakat_date(as_of))
    end

    def zakat_date(value)
      date = Date.iso8601(value.to_s) rescue nil
      date && date <= Date.current ? date : Date.current
    end

    def zakat_date_param
      { type: "string", description: "Assess as of this date (YYYY-MM-DD). Defaults to today." }
    end

    def zakat_madhab_param(description)
      { type: "string", enum: Zakat::Profile::MADHABS, description: description }
    end
end
