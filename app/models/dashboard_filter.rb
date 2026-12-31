# One dashboard widget's category or account filter, saved per user under
# users.preferences["dashboard_hidden_ids"] as { key => ids }.
#
# It stores what's hidden rather than what's shown, so a category or account
# added later shows up by itself. The ids are saved instead of travelling in
# the URL because a family's full list can outgrow what servers and proxies
# accept as an address.
class DashboardFilter
  CATEGORY_KEYS = %w[spending_trend_categories outflows_donut_categories].freeze
  ACCOUNT_KEYS = %w[spending_trend_accounts outflows_donut_accounts cashflow_sankey_accounts money_flow_accounts cashflow_donut_accounts].freeze
  KEYS = (CATEGORY_KEYS + ACCOUNT_KEYS).freeze

  PREFERENCE = "dashboard_hidden_ids".freeze

  attr_reader :key

  def initialize(user, key)
    raise ArgumentError, "unknown dashboard filter: #{key}" unless KEYS.include?(key)

    @user, @key = user, key
  end

  # Category ids can include Category::UNCATEGORIZED_FILTER_VALUE. A hidden
  # parent hides its subcategories, including ones added later.
  def hidden_ids
    hidden_in(@user.preferences)
  end

  # `ids` without the hidden ones, or nil (unfiltered) when none is hidden.
  def shown_ids(ids)
    shown = ids - hidden_ids
    shown unless shown.size == ids.size
  end

  # Only ids the form offered change, so one hidden elsewhere since the form
  # was rendered stays hidden and one added since then stays shown.
  def update!(offered_ids:, checked_ids:)
    offered = offered_ids & selectable_ids
    unchecked = offered - checked_ids - partly_checked_parent_ids(checked_ids)
    save { |hidden| ((hidden & known_ids) - offered) | unchecked }
  end

  def clear!
    save { [] }
  end

  private
    def hidden_in(preferences)
      ids = preferences&.dig(PREFERENCE, key)
      ids.is_a?(Array) ? ids : []
    end

    def save
      @user.with_locked_preferences do |preferences|
        hidden = yield(hidden_in(preferences))
        preferences[PREFERENCE] = (preferences[PREFERENCE] || {}).merge(key => hidden)
      end
    end

    def known_ids
      @known_ids ||= category_filter? ? [ *@user.family.categories.ids, Category::UNCATEGORIZED_FILTER_VALUE ] : @user.family.accounts.ids
    end

    # What a form can change. An account no longer shared with the user keeps
    # its saved choice (known_ids), in case it's shared again.
    def selectable_ids
      category_filter? ? known_ids : @user.accessible_accounts.ids
    end

    # The form unchecks a parent as soon as one of its subcategories is
    # unchecked. Saving that parent would hide the whole group.
    def partly_checked_parent_ids(checked_ids)
      category_filter? ? @user.family.categories.where(id: checked_ids).pluck(:parent_id) : []
    end

    def category_filter?
      CATEGORY_KEYS.include?(key)
    end
end
