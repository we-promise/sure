# A person's own answer to what a security is, from the holding drawer. It is
# stored as `manual` and locked, so it outranks every other writer. The row is
# shared, so it applies to every family that holds the security.
class Security::ManualClassification
  include ActiveModel::Model
  include ActiveModel::Attributes

  FIELDS = %i[asset_class asset_sub_class sector region].freeze
  FIELDS.each { |field| attribute field, :string }

  include Security::ClassificationAnswer

  # `classification_source` says who set the asset class. Without one there is
  # nothing to lock: it would keep providers out of a security nobody
  # classified, and Security::Merger would drop the answer.
  validates :asset_class, presence: true
  # The allocation files a cash position under cash whatever its class says.
  validate :security_is_not_cash

  # `previous` is what the drawer showed when it was opened. Only the fields
  # that differ from it are changed.
  def initialize(security, submitted:, previous:)
    super()
    @security = security
    @submitted = normalize(submitted)
    @previous = normalize(previous)
  end

  def self.human_attribute_name(attribute, options = {})
    attribute.to_sym.in?(FIELDS) ? I18n.t("securities.classification.#{attribute}_label") : super
  end

  # False with errors when the answer is refused, and nothing is written. The
  # other rules of the row are not checked: a provider that has since been
  # removed says nothing about this answer.
  def save
    @security.with_lock do
      assign_attributes(answer)
      next false unless valid?

      @security.assign_attributes(attributes.merge(classification_source: "manual", classification_locked: true))
      @security.save!(validate: false)
    end
  end

  private
    def normalize(values)
      FIELDS.index_with { |field| values.fetch(field).to_s.strip.presence }
    end

    def security_is_not_cash
      errors.add(:base, I18n.t("securities.classification.cash_refused")) if @security.cash?
    end

    # Reads the row, so it runs inside the lock.
    def answer
      changed = FIELDS.select { |field| @submitted[field] != @previous[field] }
      answer = @security.slice(FIELDS).symbolize_keys.merge(@submitted.slice(*changed))

      # The class and the sub-class are one answer, so they are written as the
      # pair the drawer showed. A sub-class nobody touched belongs to the old
      # class and goes with it, unless it is a fund, which can hold any class.
      if changed.intersect?(%i[asset_class asset_sub_class])
        answer.merge!(@submitted.slice(:asset_class, :asset_sub_class))
        left_over = changed.exclude?(:asset_sub_class) && @previous[:asset_class] && !fund?(answer[:asset_sub_class])
        answer[:asset_sub_class] = nil if left_over
      end

      # A listing country says nothing about what a fund holds, and does say
      # where anything else is listed.
      was_fund, is_fund = fund?(@security.asset_sub_class), fund?(answer[:asset_sub_class])
      if changed.exclude?(:region)
        answer[:region] = nil if is_fund && !was_fund && @security.region_from_listing?
        answer[:region] ||= @security.listing_region if was_fund && !is_fund
      end

      answer
    end

    def fund?(sub_class)
      sub_class.in?(Security::FUND_SUB_CLASSES)
    end
end
