class Tag < ApplicationRecord
  COLORS = %w[#e99537 #4da568 #6471eb #db5a54 #df4e92 #c44fe9 #eb5429 #61c9ea #805dee #6ad28a]

  UNCATEGORIZED_COLOR = "#737373"

  # Tag name key for i18n
  UNTAGGED_NAME_KEY = "models.tag.untagged"

  # Stable, non-localized filter value for the synthetic "Untagged" option.
  # Using an opaque sentinel (rather than the translated display name) means a real
  # tag can never collide with it, regardless of name or locale.
  UNTAGGED_FILTER_VALUE = "__untagged__"

  belongs_to :family
  has_many :filled_goal_accounts, class_name: "GoalAccount", foreign_key: :fill_tag_id, inverse_of: :fill_tag
  # Before the taggings go: they are what the amounts are read from.
  before_destroy :keep_filled_goal_amounts
  has_many :taggings, dependent: :destroy
  has_many :transactions, through: :taggings, source: :taggable, source_type: "Transaction"
  has_many :import_mappings, as: :mappable, dependent: :destroy, class_name: "Import::Mapping"

  validates :name, presence: true, uniqueness: { scope: :family }
  validates :name, exclusion: { in: [ UNTAGGED_FILTER_VALUE ] }
  validates :color, format: { with: /\A#[0-9A-Fa-f]{6}\z/ }, allow_nil: true

  scope :alphabetically, -> { order(:name, :id) }

  class << self
    def untagged
      new(name: I18n.t(UNTAGGED_NAME_KEY), color: UNCATEGORIZED_COLOR)
    end

    # Helper to get the localized name for "Untagged"
    def untagged_name
      I18n.t(UNTAGGED_NAME_KEY)
    end

    # The given tags that are on at least one of the family's transactions, as
    # a hash keyed by tag id, so a tag list can check each tag without a query
    # per row (see Category.ids_with_transactions).
    def ids_with_transactions(family:, tag_ids:)
      tag_ids = Array(tag_ids).compact
      return {} if tag_ids.empty?

      family.transactions
            .joins(:taggings)
            .where(taggings: { tag_id: tag_ids })
            .distinct
            .pluck("taggings.tag_id")
            .index_with(true)
    end
  end

  # The value the transactions-filter checkbox submits for this tag: the
  # persisted name for a real tag, or the stable sentinel for the synthetic
  # "Untagged" pseudo-tag returned by .untagged.
  def filter_value
    persisted? ? name : UNTAGGED_FILTER_VALUE
  end

  # Read-only: Security#set_tags_for is the one writer, so tagging a security
  # always takes its lock and stays inside the family.
  def securities
    Security.where(id: taggings.where(taggable_type: "Security").select(:taggable_id))
  end

  # Goals that count this tag's deposits, for the delete dialog to name.
  def filled_goal_names
    family.goals.where(id: filled_goal_accounts.select(:goal_id)).alphabetically.pluck(:name)
  end

  def replace_and_destroy!(replacement)
    raise ActiveRecord::RecordInvalid, "Replacement tag cannot be the same as the tag being destroyed" if replacement == self

    retried = false
    begin
      # A savepoint, so a unique-index error leaves an enclosing transaction usable.
      transaction(requires_new: true) do
        if replacement
          refuse_shared_fill_with!(replacement)
          move_taggings_to(replacement)
          # Properties counting this tag's transactions as costs follow them.
          Property.where(cost_tag_id: id).update_all cost_tag_id: replacement.id
          filled_goal_accounts.update_all fill_tag_id: replacement.id
        end
        destroy!
      end
    rescue ActiveRecord::RecordNotUnique => e
      # A concurrent writer gave an object the replacement after the move's
      # NOT EXISTS read. Retry once: the move then sees that row and skips it.
      raise if retried || !e.message.include?("index_taggings_unique")

      retried = true
      retry
    end
  end

  private
    # Two goals filled by one tag on one account would count the same deposits.
    # Keeping the moved goal's amount as a fixed one would not help: the other
    # goal still gains the deposits that move with the tag.
    def refuse_shared_fill_with!(replacement)
      links = filled_goal_accounts.joins(:goal).where.not(goals: { state: Goal::RELEASED_STATES })
      conflict = links.includes(:goal).order(:account_id).lazy.filter_map do |link|
        link.goal.tag_fill_conflict_on(link.account_id, replacement.id)
      end.first
      return if conflict.nil?

      errors.add(:base, :replacement_fills_goal, tag_name: replacement.name, goal_name: conflict.goal.name)
      raise ActiveRecord::RecordNotDestroyed.new(errors.full_messages.to_sentence, self)
    end

    # Deleting a label must not take back money set aside for a goal: each link
    # keeps what the tag had put in it, as a fixed amount, and what was spent
    # stays counted on the goal. Both are final, so a transaction that cannot be
    # converted yet stops the deletion.
    def keep_filled_goal_amounts
      # The whole family is going, its goals included.
      return if destroyed_by_association

      # In the order a goal being saved or spent from takes them.
      filled_goal_accounts.distinct.pluck(:account_id).sort.each { |account_id| Goal.lock_whole_account_claims!(account_id) }
      goals = Goal.where(id: filled_goal_accounts.select(:goal_id)).order(:id).lock.index_by(&:id)
      links = filled_goal_accounts.includes(:account).order(:id).lock.to_a
      fills = Goal::TagFill.for_links(GoalAccount.where(id: links.map(&:id)))

      missing = fills.values.flat_map(&:missing_currencies).uniq
      return refuse_deletion_without_rate(missing) if missing.any?

      links.group_by(&:goal_id).each do |goal_id, goal_links|
        goals.fetch(goal_id).record_tag_spending!(goal_links.to_h { |link| [ link.account, fills.fetch(link.id) ] })
      end
      links.each do |link|
        link.update_columns(allocated_amount: fills.fetch(link.id).amount, fill_tag_id: nil, updated_at: Time.current)
      end
    rescue Money::ConversionError => e
      refuse_deletion_without_rate([ e.from_currency ])
    end

    def refuse_deletion_without_rate(currencies)
      errors.add(:base, :missing_exchange_rate, currencies: currencies.to_sentence)
      throw :abort
    end

    # Skips objects that already carry the replacement: moving their row would
    # tag them twice. Their old row goes with destroy!. The type is compared the
    # way index_taggings_unique keys it, with a missing type folded to '', so the
    # two always agree.
    def move_taggings_to(replacement)
      taggings.where(<<~SQL, replacement.id).update_all(tag_id: replacement.id)
        NOT EXISTS (
          SELECT 1 FROM taggings carried
          WHERE carried.tag_id = ?
            AND COALESCE(carried.taggable_type, '') = COALESCE(taggings.taggable_type, '')
            AND carried.taggable_id = taggings.taggable_id
        )
      SQL
      # A loaded taggings association still lists the moved rows, and destroy!
      # would delete them by id.
      taggings.reset
    end
end
