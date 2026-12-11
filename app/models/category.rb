class Category < ApplicationRecord
  # UUID v4 format without anchors for ancestry gem's composite pattern matching
  # Format: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx (32 hex digits with hyphens)
  UUID_PATTERN = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i

  # Add ancestry support for unlimited nesting with UUID primary keys
  # Note: No anchors (\A, \z) - ancestry gem adds its own anchors when building the full validation pattern
  # The ancestry gem provides virtual parent_id/parent methods calculated from ancestry column
  has_ancestry orphan_strategy: :rootify,
               primary_key_format: UUID_PATTERN

  has_many :transactions, dependent: :nullify, class_name: "Transaction"
  has_many :import_mappings, as: :mappable, dependent: :destroy, class_name: "Import::Mapping"

  belongs_to :family

  has_many :budget_categories, dependent: :destroy
  has_many :subcategories,
         -> { order(:name) },
         class_name: "Category",
         foreign_key: :parent_id,
         dependent: :nullify
  belongs_to :parent, class_name: "Category", optional: true

  # Set by .uncategorized so #filter_value can identify the synthetic instance
  # without a locale-sensitive name comparison. Not a DB column.
  attr_writer :synthetic_uncategorized

  # Stable, non-localized filter value for the synthetic "Uncategorized" option.
  # Using an opaque sentinel (rather than the translated display name) means a real
  # category can never collide with it, regardless of name or locale.
  UNCATEGORIZED_FILTER_VALUE = "__uncategorized__"

  validates :name, :color, :lucide_icon, :family, presence: true
  validates :color, format: { with: /\A#[0-9A-Fa-f]{6}\z/ }
  validates :name, uniqueness: { scope: :family_id }
  validates :name, exclusion: { in: [ UNCATEGORIZED_FILTER_VALUE ] }

  validate :prevent_circular_ancestry
  validate :parent_in_same_family

  # Keep parent_id column in sync with ancestry for SQL queries
  # Ancestry gem provides virtual parent_id from ancestry column, but SQL needs physical column
  before_save :sync_parent_id_from_ancestry

  before_save :inherit_color_from_parent
  after_update :propagate_color_to_subcategories, if: :saved_change_to_color?

  # prepend: runs before dependent: :nullify's own before_destroy, so the
  # reassignment (which touches entries to bust report caches) still sees the
  # transactions; nullify then runs as the safety net.
  before_destroy :reassign_transactions_to_nothing, prepend: true

  scope :alphabetically, -> { order(:name) }
  scope :recently_used, -> { where.not(last_used_at: nil).order(last_used_at: :desc) }
  scope :alphabetically_by_hierarchy, -> {
    left_joins(:parent)
      .order(Arel.sql("COALESCE(parents_categories.name, categories.name)"))
      .order(Arel.sql("parents_categories.name IS NOT NULL"))
      .order(:name, :id)
  }
  scope :roots, -> { where(parent_id: nil) }
  scope :incomes, -> { all }
  scope :expenses, -> { all }
  scope :leaves, -> { where.not(id: select(:parent_id).distinct) }
  scope :with_depth, ->(depth) { where(ancestry_depth: depth) }
  # The default Fees category. Its stored name is in the locale active when it
  # was created, which can be any member's (transfer fees create it under the
  # request's locale), so every supported locale's name counts.
  scope :fees, -> { where(name: LanguagesHelper::SUPPORTED_LOCALES.map { |locale| I18n.t(FEES_NAME_KEY, locale: locale) }.uniq) }

  COLORS = %w[#e99537 #4da568 #6471eb #db5a54 #df4e92 #c44fe9 #eb5429 #61c9ea #805dee #6ad28a]

  UNCATEGORIZED_COLOR = "#737373"
  OTHER_INVESTMENTS_COLOR = "#e99537"
  TRANSFER_COLOR = "#444CE7"
  PAYMENT_COLOR = "#db5a54"
  TRADE_COLOR = "#e99537"

  ICON_KEYWORDS = {
    /income|salary|paycheck|wage|earning/                          => "circle-dollar-sign",
    /groceries|grocery|supermarket/                                => "shopping-bag",
    /food|dining|restaurant|meal|lunch|dinner|breakfast/           => "utensils",
    /coffee|cafe|café/                                             => "coffee",
    /shopping|retail/                                              => "shopping-cart",
    /transport|transit|commute|subway|metro/                       => "bus",
    /parking/                                                      => "circle-parking",
    /car|auto|vehicle/                                             => "car",
    /gas|fuel|petrol/                                              => "fuel",
    /flight|airline/                                               => "plane",
    /travel|trip|vacation|holiday/                                 => "plane",
    /hotel|lodging|accommodation/                                  => "hotel",
    /movie|cinema|film|theater|theatre/                            => "film",
    /music|concert/                                                => "music",
    /game|gaming/                                                  => "gamepad-2",
    /entertainment|leisure/                                        => "drama",
    /sport|fitness|gym|workout|exercise/                           => "dumbbell",
    /pharmacy|drug|medicine|pill|medication|dental|dentist/        => "pill",
    /health|medical|clinic|doctor|physician/                       => "stethoscope",
    /personal care|beauty|salon|spa|hair/                          => "scissors",
    /mortgage|rent/                                                => "home",
    /home|house|apartment|housing/                                 => "home",
    /improvement|renovation|remodel/                               => "hammer",
    /repair|maintenance/                                           => "wrench",
    /electric|power|energy/                                        => "zap",
    /water|sewage/                                                 => "waves",
    /internet|cable|broadband|subscription|streaming/              => "wifi",
    /utilities|utility/                                            => "lightbulb",
    /phone|telephone/                                              => "phone",
    /mobile|cell/                                                  => "smartphone",
    /insurance/                                                    => "shield",
    /gift|present/                                                 => "gift",
    /donat|charity|nonprofit/                                      => "hand-helping",
    /tax|irs|revenue/                                              => "landmark",
    /loan|debt|credit card/                                        => "credit-card",
    /service|professional/                                         => "briefcase",
    /fee|charge/                                                   => "receipt",
    /bank|banking/                                                 => "landmark",
    /saving/                                                       => "piggy-bank",
    /invest|stock|fund|portfolio/                                  => "trending-up",
    /pet|dog|cat|animal|vet/                                       => "paw-print",
    /education|school|university|college|tuition/                  => "graduation-cap",
    /book|reading|library/                                         => "book",
    /child|kid|baby|infant|daycare/                                => "baby",
    /cloth|apparel|fashion|wear/                                   => "shirt",
    /ticket/                                                       => "ticket"
  }.freeze

  # Category name keys for i18n
  UNCATEGORIZED_NAME_KEY = "models.category.uncategorized"
  OTHER_INVESTMENTS_NAME_KEY = "models.category.other_investments"
  INVESTMENT_CONTRIBUTIONS_NAME_KEY = "models.category.investment_contributions"
  FEES_NAME_KEY = "models.category.defaults.fees"
  DEFAULT_CATEGORY_TRANSLATION_KEYS = %w[
    income
    food_and_drink
    groceries
    shopping
    transportation
    travel
    entertainment
    healthcare
    personal_care
    home_improvement
    mortgage_rent
    utilities
    subscriptions
    insurance
    sports_and_fitness
    gifts_and_donations
    taxes
    loan_payments
    services
    fees
    savings_and_investments
  ].freeze

  class Group
    attr_reader :category, :subcategories

    delegate :name, :color, to: :category

    # NOTE: if `categories` is a filtered/partial collection, any child whose
    # parent isn't included is silently dropped (it's grouped under its
    # parent_id, but that parent never appears in `roots`). Every current
    # call site passes the full family category list, so this is latent
    # today — pass a filtered scope with care.
    def self.for(categories)
      categories = categories.to_a
      roots = categories.select { |category| category.parent_id.nil? }
      children_by_parent = categories.group_by(&:parent_id)

      roots.map do |root|
        descendants = []
        seen = Set.new([ root.id ])
        children = lambda do |parent|
          (children_by_parent[parent.id] || []).sort_by(&:name).each do |child|
            next unless seen.add?(child.id)

            descendants << child
            children.call(child)
          end
        end
        children.call(root)
        new(root, descendants)
      end.sort_by { |group| group.category.name }
    end

    # Builds [label, id] pairs for plain HTML <select> elements, ordered
    # parent-then-children with children visually indented. Native <select>
    # options can't render icons, so we use a unicode arrow prefix (regular
    # leading spaces collapse in <option> text).
    #
    # Pass indent: false when the result is used as a display-label lookup
    # rather than rendered as actual <select> options (e.g. Rule::Action and
    # Rule::Condition#value_display), so the cosmetic arrow doesn't leak into
    # plain-text summaries.
    def self.select_options(categories, indent: true)
      self.for(categories).flat_map do |group|
        [ [ group.category.name, group.category.id ] ] +
          group.subcategories.map do |sub|
            depth = [ category_depth(sub) - 1, 0 ].max
            prefix = indent ? ("↳ " * (depth + 1)) : ""
            [ "#{prefix}#{sub.name}", sub.id ]
          end
      end
    end

    def self.category_depth(category)
      depth = 0
      current = category
      seen = Set.new
      while current&.parent_id.present? && seen.exclude?(current.id)
        seen << current.id
        depth += 1
        current = current.parent
      end
      depth
    end

    def initialize(category, subcategories = nil)
      @category = category
      @subcategories = subcategories || []
    end

    def subcategories_by_parent(parent_id)
      @subcategories.select { |sc| sc.parent_id == parent_id }
    end
  end

  class << self
    def ids_with_transactions(family:, category_ids:)
      category_ids = Array(category_ids).compact
      return {} if category_ids.empty?

      family.transactions
            .where(category_id: category_ids)
            .distinct
            .pluck(:category_id)
            .index_with(true)
    end

    # Categories a family has manually assigned recently — a shortcut above the
    # alphabetical list, not a replacement for it. See Transaction#record_category_usage!
    # for where last_used_at is touched (only on a real human pick via one of the
    # manual assignment controllers, not rule/import auto-assignment).
    def recently_used_for(family:, excluding: [], limit: 4)
      family.categories
            .recently_used
            .excluding(Array(excluding).compact)
            .limit(limit)
    end

    def suggested_icon(name)
      name_down = name.to_s.downcase

      ICON_KEYWORDS.each do |pattern, icon|
        return icon if name_down.match?(pattern)
      end

      "shapes"
    end

    def icon_codes
      %w[
        ambulance apple award baby badge-dollar-sign banknote barcode bar-chart-3 bath
        battery bed-single beer bike bluetooth bone book book-open briefcase building bus
        cake calculator calendar-heart calendar-range camera car cat chart-line
        circle-dollar-sign circle-parking coffee coins compass cookie cooking-pot
        credit-card dices dog drama drill droplet drum dumbbell film flame flower flower-2
        fuel gamepad-2 gem gift glasses globe graduation-cap hammer hand-heart
        hand-helping heart-handshake handshake headphones heart heart-pulse home hotel
        house ice-cream-cone key landmark laptop leaf lightbulb luggage mail map-pin
        martini mic monitor moon music package palette party-popper paw-print pen pencil
        percent phone pie-chart piggy-bank pill pizza plane plug popcorn power printer
        puzzle receipt receipt-text ribbon scale scissors settings shield shield-plus
        shirt shopping-bag shopping-basket shopping-cart smartphone sparkles sprout
        stethoscope store sun tablet-smartphone tag target tent thermometer ticket train
        trees tree-palm trending-up trophy truck tv umbrella undo-2 unplug users utensils
        video wallet wallet-cards waves wifi wine wrench zap
      ]
    end

    def bootstrap!
      default_categories.each do |name, color, icon|
        find_or_create_by!(name: name) do |category|
          category.color = color
          category.lucide_icon = icon
        end
      end
    end

    def uncategorized
      new(
        name: I18n.t(UNCATEGORIZED_NAME_KEY),
        color: UNCATEGORIZED_COLOR,
        lucide_icon: "circle-dashed"
      ).tap { |category| category.synthetic_uncategorized = true }
    end

    def other_investments
      new(
        name: I18n.t(OTHER_INVESTMENTS_NAME_KEY),
        color: OTHER_INVESTMENTS_COLOR,
        lucide_icon: "trending-up"
      )
    end

    # Helper to get the localized name for uncategorized
    def uncategorized_name
      I18n.t(UNCATEGORIZED_NAME_KEY)
    end

    # Returns all possible uncategorized names across all supported locales
    # Used to detect uncategorized filter regardless of URL parameter language
    def all_uncategorized_names
      LanguagesHelper::SUPPORTED_LOCALES.map do |locale|
        I18n.t(UNCATEGORIZED_NAME_KEY, locale: locale)
      end.uniq
    end

    # Helper to get the localized name for other investments
    def other_investments_name
      I18n.t(OTHER_INVESTMENTS_NAME_KEY)
    end

    # Helper to get the localized name for investment contributions
    def investment_contributions_name
      I18n.t(INVESTMENT_CONTRIBUTIONS_NAME_KEY)
    end

    # Returns all possible investment contributions names across all supported locales
    # Used to detect investment contributions category regardless of locale
    def all_investment_contributions_names
      LanguagesHelper::SUPPORTED_LOCALES.map do |locale|
        I18n.t(INVESTMENT_CONTRIBUTIONS_NAME_KEY, locale: locale)
      end.uniq
    end

    def localized_default_name_for(name)
      i18n_key = default_category_translation_key_for(name)

      i18n_key ? I18n.t(i18n_key, default: name) : name
    end

    private
      def default_category_translation_key_for(name)
        default_category_translation_keys_by_name[name.to_s]
      end

      def default_category_translation_keys_by_name
        @default_category_translation_keys_by_name ||= begin
          # Default categories store the translated name in the `name` column, so
          # older families may have default names from any supported locale. This
          # display-layer bridge maps those known labels back to their i18n key
          # before rendering in the current locale. A future schema-level
          # default_key would remove the ambiguity with user-created categories.
          i18n_keys = DEFAULT_CATEGORY_TRANSLATION_KEYS.index_with { |key| "models.category.defaults.#{key}" }
          i18n_keys["uncategorized"] = UNCATEGORIZED_NAME_KEY
          i18n_keys["other_investments"] = OTHER_INVESTMENTS_NAME_KEY
          i18n_keys["investment_contributions"] = INVESTMENT_CONTRIBUTIONS_NAME_KEY

          LanguagesHelper::SUPPORTED_LOCALES.each_with_object({}) do |locale, mapping|
            i18n_keys.each_value do |i18n_key|
              translated_name = I18n.t(i18n_key, locale: locale, default: nil)
              mapping[translated_name.to_s] ||= i18n_key if translated_name.present?
            end
          end
        end
      end

      def default_categories
        [
          [ I18n.t("models.category.defaults.income"),                "#22c55e", "circle-dollar-sign" ],
          [ I18n.t("models.category.defaults.food_and_drink"),        "#f97316", "utensils" ],
          [ I18n.t("models.category.defaults.groceries"),             "#407706", "shopping-bag" ],
          [ I18n.t("models.category.defaults.shopping"),              "#3b82f6", "shopping-cart" ],
          [ I18n.t("models.category.defaults.transportation"),        "#0ea5e9", "bus" ],
          [ I18n.t("models.category.defaults.travel"),                "#2563eb", "plane" ],
          [ I18n.t("models.category.defaults.entertainment"),         "#a855f7", "drama" ],
          [ I18n.t("models.category.defaults.healthcare"),            "#4da568", "pill" ],
          [ I18n.t("models.category.defaults.personal_care"),         "#14b8a6", "scissors" ],
          [ I18n.t("models.category.defaults.home_improvement"),      "#d97706", "hammer" ],
          [ I18n.t("models.category.defaults.mortgage_rent"),         "#b45309", "home" ],
          [ I18n.t("models.category.defaults.utilities"),             "#eab308", "lightbulb" ],
          [ I18n.t("models.category.defaults.subscriptions"),         "#6366f1", "wifi" ],
          [ I18n.t("models.category.defaults.insurance"),             "#0284c7", "shield" ],
          [ I18n.t("models.category.defaults.sports_and_fitness"),    "#10b981", "dumbbell" ],
          [ I18n.t("models.category.defaults.gifts_and_donations"),   "#61c9ea", "hand-helping" ],
          [ I18n.t("models.category.defaults.taxes"),                 "#dc2626", "landmark" ],
          [ I18n.t("models.category.defaults.loan_payments"),         "#e11d48", "credit-card" ],
          [ I18n.t("models.category.defaults.services"),              "#7c3aed", "briefcase" ],
          [ I18n.t("models.category.defaults.fees"),                  "#6b7280", "receipt" ],
          [ I18n.t("models.category.defaults.savings_and_investments"), "#059669", "piggy-bank" ],
          [ investment_contributions_name,                       "#0d9488", "trending-up" ]
        ]
      end
  end

  def inherit_color_from_parent
    self.color = parent.color if subcategory? && parent
  end

  def replace_and_destroy!(replacement)
    transaction do
      Transaction.reassign_category!(transactions, replacement&.id)

      children.to_a.each { |child| child.update!(parent: replacement) }

      destroy!
    end
  end

  def parent?
    if association(:subcategories).loaded?
      subcategories.any?
    else
      subcategories.exists?
    end
  end

  def subcategory?
    parent_id.present?
  end

  def parent_id=(value)
    if value.present? && !Category.exists?(id: value)
      write_attribute(:parent_id, value)
      self.ancestry = nil
    else
      super
    end
  end

  def parent
    super
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def name_with_parent
    names = []
    current = self
    seen = Set.new
    while current
      break if seen.include?(current.id)
      seen << current.id
      names.unshift(current.name)
      current = current.send(:safe_parent)
    end
    names.join(" > ")
  end

  def display_name
    self.class.localized_default_name_for(name)
  end

  # True if `candidate` matches this category's display name in ANY
  # supported locale, not just the current one -- a name generated (or
  # persisted by a background job) under one locale must still be
  # recognized as "this category" when compared under a different one. For
  # a default category this checks every locale's translation of its i18n
  # key; for a custom (non-default) category the raw `name` is the only
  # locale-independent label there is.
  def any_locale_display_name_matches?(candidate)
    return false if candidate.blank?

    normalized = candidate.strip
    return true if normalized.casecmp?(name)

    i18n_key = self.class.send(:default_category_translation_key_for, name)
    return false unless i18n_key

    LanguagesHelper::SUPPORTED_LOCALES.any? do |locale|
      translated = I18n.t(i18n_key, locale: locale, default: nil)
      translated.present? && normalized.casecmp?(translated)
    end
  end

  def display_name_with_parent
    names = []
    current = self
    seen = Set.new
    while current
      names.unshift(current.display_name)
      break if seen.include?(current.id)
      seen << current.id
      current = current.send(:safe_parent)
    end
    names.join(" > ")
  end

  def hierarchy_path
    path.map(&:name).join(" > ")
  end

  def leaf?
    !has_children?
  end

  def all_descendants
    descendants # ancestry gem method
  end

  def root_ancestor
    root # ancestry gem method
  end

  # Predicate: is this the synthetic "Uncategorized" category?
  def uncategorized?
    !persisted? && name == I18n.t(UNCATEGORIZED_NAME_KEY)
  end

  # The value the transactions-filter checkbox submits for this category: the
  # persisted name for a real category, or the stable sentinel for the
  # synthetic "Uncategorized" pseudo-category returned by .uncategorized.
  #
  # Uses the explicit synthetic_uncategorized marker set by .uncategorized, not
  # uncategorized? -- that predicate compares name against I18n.t in the *current*
  # locale, so it would give the wrong answer if the instance were built under one
  # locale and read under another.
  def filter_value
    @synthetic_uncategorized ? UNCATEGORIZED_FILTER_VALUE : name
  end

  # Predicate: is this the synthetic "Other Investments" category?
  def other_investments?
    !persisted? && name == I18n.t(OTHER_INVESTMENTS_NAME_KEY)
  end

  # Predicate: is this any synthetic (non-persisted) category?
  def synthetic?
    uncategorized? || other_investments?
  end

  private
    def safe_parent
      parent
    rescue ActiveRecord::RecordNotFound
      nil
    end

    def prevent_circular_ancestry
      return unless parent_id.present?

      # We can only check for cycles if this record has an ID (UUIDs are typically assigned before save)
      return if id.nil?

      # Use ancestry's ancestor traversal to detect cycles: the new parent cannot be self
      # and cannot have this category as one of its ancestors.
      candidate_parent = safe_parent
      if candidate_parent && (candidate_parent.id == id || candidate_parent.ancestor_ids.include?(id))
        errors.add(:parent, "cannot be a descendant of this category")
      end
    end

    def propagate_color_to_subcategories
      all_descendants.update_all(color: color, updated_at: Time.current)
    end

    def reassign_transactions_to_nothing
      Transaction.reassign_category!(transactions, nil)
    end

    def parent_in_same_family
      candidate_parent = safe_parent
      return if candidate_parent.nil? || candidate_parent.family_id == family_id

      errors.add(:parent, :invalid)
    end

    # Sync the physical parent_id column with ancestry's virtual parent_id
    # This allows SQL queries to use c.parent_id without knowing ancestry's internal format
    def sync_parent_id_from_ancestry
      # Use write_attribute to avoid triggering ancestry's parent_id= setter
      write_attribute(:parent_id, parent_id)
    end

    def monetizable_currency
      family.currency
    end
end
