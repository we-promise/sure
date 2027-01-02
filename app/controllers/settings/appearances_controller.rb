class Settings::AppearancesController < ApplicationController
  layout "settings"

  # Renders the user's appearance settings page (the form for #update).
  def show
    @user = Current.user
  end

  # Updates the submitted Appearance preferences under a pessimistic
  # user-row lock. Account-group selections are filtered to known accountable
  # keys; preferences omitted from the form are preserved as-is.
  def update
    @user = Current.user
    @user.with_locked_preferences do |updated_prefs|
      updated_prefs["show_split_grouped"] = params.dig(:user, :show_split_grouped) == "1" if params.dig(:user, :show_split_grouped)
      updated_prefs["dashboard_two_column"] = params.dig(:user, :dashboard_two_column) == "1" if params.dig(:user, :dashboard_two_column)
      updated_prefs["disable_modal_click_outside"] = params.dig(:user, :disable_modal_click_outside) == "1" if params.dig(:user, :disable_modal_click_outside)
      # "Always expand" account groups on the dashboard balance sheet. The form
      # posts one checkbox per accountable type; unchecked boxes are hidden
      # fields that submit an empty string, so when the checkboxes are in the
      # form the param is always present (an array, possibly empty). We only
      # write it when present so a form that omits the checkboxes (e.g. a
      # two-column-only form) never wipes the stored selection.
      if (account_groups = params.dig(:user, :account_groups))
        # Unchecked boxes arrive as empty strings (one per hidden field); keep
        # only the actually-selected keys, and validate against known types so
        # arbitrary strings can't be injected into the JSONB column.
        valid_keys = Accountable::TYPES.map(&:underscore)
        selected = (account_groups.is_a?(Array) ? account_groups : [ account_groups ])
        updated_prefs["always_expanded_account_groups"] = selected.select { |k| valid_keys.include?(k) }
      end

      if params.dig(:user, :transactions_compact)
        updated_prefs["transactions_compact"] = params.dig(:user, :transactions_compact) == "1"
      end

      if params.dig(:user, :transactions_group_by_date)
        updated_prefs["transactions_group_by_date"] = params.dig(:user, :transactions_group_by_date) == "1"
      end

      if params.dig(:user, :transactions_show_notes)
        updated_prefs["transactions_show_notes"] = params.dig(:user, :transactions_show_notes) == "1"
      end

      if params.dig(:user, :transactions_per_page)
        per_page = params.dig(:user, :transactions_per_page).to_i
        allowed = User::TRANSACTIONS_PER_PAGE_OPTIONS
        updated_prefs["transactions_per_page"] = per_page if allowed.include?(per_page)
      end

      # Account order is a column, not a preference; unknown keys are ignored.
      account_order = params.dig(:user, :default_account_order)
      @user.default_account_order = account_order if AccountOrder::ORDERS.key?(account_order.to_s)
      # Grouping levels for the account lists. Level 1 falls back to the
      # account type, a blank level 2 means "one level only"; anything outside
      # the known dimensions is dropped.
      AccountGrouping::VIEWS.each do |view|
        { "account_grouping_primary" => :"account_grouping_primary_#{view}",
          "account_grouping" => :"account_grouping_#{view}" }.each do |pref_key, param_key|
          next unless params.dig(:user, param_key)

          dimension = params.dig(:user, param_key).to_s
          updated_prefs[pref_key] = (updated_prefs[pref_key] || {}).merge(
            view => (AccountGrouping.valid_dimension?(dimension) ? dimension : nil)
          ).compact
        end
      end
      if (label = params.dig(:user, :custom_account_group_label))
        updated_prefs["custom_account_group_label"] = label.to_s.delete("\u0000").squish.first(AccountGrouping::CUSTOM_GROUP_MAX_LENGTH).presence
        updated_prefs.delete("custom_account_group_label") if updated_prefs["custom_account_group_label"].nil?
      end
    end

    # Family-wide (not a per-user preference, unlike the toggles above): it
    # controls what gets written to shared transaction data regardless of
    # which family member is logged in, so only an admin may change it --
    # same restriction as the other family-level settings in UsersController.
    if @user.admin? && params.dig(:family, :auto_generate_transaction_names)
      Current.family.update!(auto_generate_transaction_names: params.dig(:family, :auto_generate_transaction_names) == "1")
    end

    redirect_to settings_appearance_path
  end
end
