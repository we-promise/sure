# The lunar year the wealth has to stay above nisab for.
class Zakah::Hawl
  # *_on are Dates and *_hijri their Zakah::HijriDate, nil when unknown.
  Status = Data.define(:found_start_on, :confirmed_start_on, :anniversary_on, :complete, :gaps,
                       :confirmed_start_hijri, :anniversary_hijri) do
    def initialize(confirmed_start_hijri: nil, anniversary_hijri: nil, **)
      super
    end
  end

  attr_reader :user

  def initialize(user)
    @user = user
  end

  # today is a Date in the family's time zone (Date.current in a request).
  def status(today)
    start_on = setting.hawl_start_on if setting.hawl_confirmed_at.present?
    # Without the user's date there is none: finding one from balance history
    # isn't built yet.
    return unknown_status([ Zakah::Gap::NOT_BUILT ]) if start_on.nil?

    gaps = []

    start_hijri = calendar.from_date(start_on)
    anniversary_on = calendar.anniversary(start_on, missing_day: rules.fetch(:missing_day))
    anniversary_hijri = anniversary_on && calendar.from_date(anniversary_on)
    gaps << outside_calendar_gap(start_on, start_hijri) if anniversary_hijri.nil?

    Status.new(found_start_on: nil, confirmed_start_on: start_on, anniversary_on: anniversary_on,
               complete: complete?(today, anniversary_on), gaps: gaps,
               confirmed_start_hijri: start_hijri, anniversary_hijri: anniversary_hijri)
  end

  private
    # Reads never create a row; the default madhab comes from the column default.
    def setting = @setting ||= user.zakah_setting || ZakahSetting.new

    def rules = setting.rules.hawl.value

    def calendar = @calendar ||= Zakah::Calendar.for(rules.fetch(:calendar))

    def complete?(today, anniversary_on)
      return false if anniversary_on.nil?

      case rules.fetch(:anniversary_check)
      when :on_anniversary then today >= anniversary_on
      else raise ArgumentError, "unknown anniversary_check: #{rules.fetch(:anniversary_check).inspect}"
      end
    end

    # Names the date the calendar can't place: the start itself, or only the
    # anniversary a year later.
    def outside_calendar_gap(start_on, start_hijri)
      if start_hijri.nil?
        Zakah::Gap.new(reason: :outside_calendar_range, subject: :hawl_start_on, on: start_on)
      else
        Zakah::Gap.new(reason: :outside_calendar_range, subject: :anniversary_on)
      end
    end

    def unknown_status(gaps)
      Status.new(found_start_on: nil, confirmed_start_on: nil, anniversary_on: nil, complete: false, gaps: gaps,
                 confirmed_start_hijri: nil, anniversary_hijri: nil)
    end
end
