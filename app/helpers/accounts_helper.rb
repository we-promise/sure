module AccountsHelper
  def summary_card(title:, footer: nil, &block)
    content = capture(&block)
    render "accounts/summary_card", title: title, content: content, footer: footer
  end

  def sync_path_for(account)
    # Always use the account sync path, which handles syncing all providers
    sync_account_path(account)
  end

  # How long a sidebar sparkline frame may spend fetching before
  # `turbo_frame_timeout_controller` replaces it with a warning badge.
  SPARKLINE_FRAME_TIMEOUT_MS = 10_000

  # Shared by the group-level and the per-account sparkline frames so the two
  # call sites cannot drift apart.
  #
  # Those frames are `loading: "lazy"`: Turbo fetches them when they scroll
  # into view, which can be long after they render, or never, so the countdown
  # has to time the request rather than the element. The frames declare when it
  # starts and when it stops.
  def sparkline_frame_data
    {
      controller: "turbo-frame-timeout",
      action: "turbo:before-fetch-request->turbo-frame-timeout#startTimeout " \
              "turbo:before-frame-render->turbo-frame-timeout#clearTimeout " \
              "turbo:fetch-request-error->turbo-frame-timeout#handleError",
      turbo_frame_timeout_timeout_value: SPARKLINE_FRAME_TIMEOUT_MS
    }
  end

  # The activity Filter menu leaves out the account itself, AI status and
  # attachments (the account search applies neither), and manual
  # reconciliation on an account with a live sync.
  def account_activity_excluded_filters(account)
    excluded = %w[account_filter ai_filter attachment_filter]
    excluded << "reconcile_status_filter" unless account.manual?
    excluded
  end

  # Returns the account id segment from `/accounts/<id>(/...)?`, or nil.
  # Used as a cache-key component so the sidebar's active-link styling is
  # correct without busting the cache for every unrelated path change.
  def sidebar_active_account_id
    match = request.path.match(%r{\A/accounts/([\w-]+)})
    match && match[1]
  end

  # The id of the permanent wrapper around a sidebar sparkline frame. On a
  # Turbo visit, an element marked data-turbo-permanent is carried over to the
  # new page when that page has one with the same id, so the chart already
  # drawn stays instead of being fetched and drawn again. The id names the copy
  # of the sidebar it sits in (each tab panel, and the mobile one), since ids
  # must be unique, and the series version, so a chart whose data changed is
  # replaced by a fresh frame.
  def sidebar_sparkline_wrapper_id(copy, subject, version)
    "sparkline_keep_#{copy}_#{subject}_#{Digest::MD5.hexdigest(version.to_s)[0, 12]}"
  end

  # The id of the permanent wrapper around a sidebar account logo, for the
  # same reason as the sparklines': a new <img> shows the initials beneath it
  # until the image loads, so every visit flashed them. It changes with what
  # the logo shows (the image, and the name and colour of the initials), not
  # with its URL, which changes at the daily rollover where stored URLs
  # expire (Account#logo_identity).
  def sidebar_logo_wrapper_id(copy, account, color)
    "logo_keep_#{copy}_#{account.id}_#{Digest::MD5.hexdigest([ account.logo_identity, account.name, color ].join("|"))[0, 12]}"
  end

  # See kept_element_controller.js: a morph refresh never removes a permanent
  # element, so one the refreshed page no longer has removes itself.
  def kept_element_data
    { turbo_permanent: true, controller: "kept-element", action: "turbo:before-render@document->kept-element#dropIfGone" }
  end

  # Versions for the sidebar's sparkline URLs, keyed by account id and by group
  # accountable, computed together rather than per account.
  def sidebar_sparkline_versions(family)
    @sidebar_sparkline_versions ||= begin
      groups = family.balance_sheet.account_groups
      Account.sparkline_versions(groups.flat_map(&:accounts).map(&:account))
        .merge(AccountableSparkline.versions(groups.map(&:accountable_type).uniq))
    end
  end

  # Cache key for `accounts/_account_sidebar_tabs.html.erb`.
  # Kept here (not in the ERB) so the partial stays render-only.
  #
  # The user's account access comes from `Current.account_share_version`, the
  # same source the other share-scoped caches use.
  def account_sidebar_tabs_cache_key(family:, active_tab:, mobile:)
    # Linking or unlinking a provider doesn't touch the account, but changes its sparkline versions.
    providers_version = AccountProvider.where(account_id: family.accounts.select(:id))
      .pick(Arel.sql("count(*)"), Arel.sql("max(account_providers.updated_at)"))

    [
      family.build_cache_key("account_sidebar_tabs_v14", invalidate_on_data_updates: true),
      Current.user&.id,
      Current.account_share_version,
      providers_version,
      active_tab,
      mobile,
      I18n.locale,
      # Sparkline URLs carry a version that rolls over with the 30-day window.
      Date.current,
      sidebar_active_account_id,
      # Fold the per-user "start expanded by default" preference into the key
      # so toggling it in Settings busts the 12h fragment cache immediately
      # (this partial renders with skip_digest: true, so the template digest
      # would not otherwise reflect the change).
      Current.user&.always_expanded_account_groups&.sort,
      # Brandfetch logo URLs carry the client id and the logo size, so
      # changing either in Settings must bust the cached sidebar too.
      Digest::SHA256.hexdigest(Setting.brand_fetch_client_id.to_s),
      Setting.brand_fetch_logo_size,
      # Changing the account order, or dragging an account in the manual
      # order, must re-render the sidebar right away rather than after the
      # 12h expiry.
      Current.user&.default_account_order,
      Current.user&.account_order&.manual? ? Digest::SHA256.hexdigest([ Current.user.manual_account_order, Current.user.preferences&.dig("manual_list_order") ].to_json) : nil,
      account_grouping_primary(:sidebar),
      account_grouping_dimension(:sidebar)
    ]
  end

  # The first grouping dimension for an account list view (default: account
  # type). Preview-only for now.
  def account_grouping_primary(view)
    return AccountGrouping::DEFAULT_PRIMARY unless Current.user&.preview_features_enabled?

    Current.user.account_grouping_primary_for(view)
  end

  # First-level account groups of a balance sheet or one of its
  # classification groups, as chosen for the given view.
  def account_groups_for(source, view:)
    source.account_groups(by: account_grouping_primary(view), user: Current.user)
  end

  # Sections of the sidebar's "All" tab as [classification group, account
  # groups], one per side, so each side's groups can be reordered on their
  # own. Grouped by another field than the account type, the same value
  # (e.g. "Not set" or one owner) forms a group among assets and among debts,
  # so the sections get headings (see account_group_section_headings?)
  # instead of showing two rows with one name.
  def account_group_sections_for(balance_sheet, view:)
    balance_sheet.classification_groups.filter_map do |classification_group|
      groups = account_groups_for(classification_group, view: view)
      [ classification_group, groups ] if groups.any?
    end
  end

  # Grouped by account type, every group belongs to one side, so the "All"
  # tab reads as one flat list.
  def account_group_section_headings?(view)
    account_grouping_primary(view) != AccountGrouping::DEFAULT_PRIMARY
  end

  # The second grouping dimension for an account list view, or nil when the
  # view groups by account type only. Preview-only for now. Reads the flag
  # from Current.user so the helper also works outside a controller render.
  def account_grouping_dimension(view)
    return nil unless Current.user&.preview_features_enabled?

    Current.user&.account_grouping_for(view)
  end

  # With the manual order, accounts, groups and subgroups can be dragged in
  # every grouping; each dimension keeps its own order.
  def account_sidebar_sortable?
    Current.user&.account_order&.manual? || false
  end

  # Data attributes of one of the sidebar's sortable lists. list is the name
  # the shared sortable-list controller runs under; each nesting level
  # (groups, subgroups, accounts) needs its own (see
  # sortable_list_controller.js). Copies of a list in other tabs share the
  # url and mirror each move.
  def sidebar_sortable_list_data(list, url:, param:)
    prefix = list.underscore
    {
      controller: list,
      "#{prefix}_url_value": url,
      "#{prefix}_param_value": param,
      "#{prefix}_hold_delay_value": 400,
      "#{prefix}_save_timeout_value": 10_000,
      "#{prefix}_mirror_lists_value": true,
      action: "dragover->#{list}#dragOver drop->#{list}#drop account-sort-mode:stop@window->#{list}#releaseKeyboardGrab turbo:before-visit@window->#{list}#saveBeforeVisit"
    }
  end

  # Data attributes of a row in one of those lists. Rows of every level
  # carry their id in data-sortable-list-id.
  def sidebar_sortable_item_data(list, id)
    {
      "#{list.underscore}_target": "item",
      sortable_list_id: id,
      action: "dragstart->#{list}#dragStart dragend->#{list}#dragEnd"
    }
  end

  # Subgroups to render inside a first-level group for the given view, or
  # an empty array when the view has no second level (see AccountGrouping).
  def account_subgroups(account_group, view:)
    dimension = account_grouping_dimension(view)
    return [] unless dimension

    account_group.subgroups(dimension, user: Current.user)
  end

  # Values already used for the custom group field on accounts the user can
  # see, offered as suggestions in the account form.
  def account_custom_group_suggestions
    return [] unless Current.user

    Current.user.accessible_accounts
      .where.not(custom_group: nil)
      .distinct
      .order(:custom_group)
      .pluck(:custom_group)
  end

  # Where the icon shown for the account comes from, for the account form.
  def account_logo_caption(account)
    key = if account.logo_brandfetch? && account.brandfetch_logo_url then "brandfetch"
    elsif account.stored_logo_url then account.logo_source || "uploaded"
    elsif account.brandfetch_logo_url then "brandfetch"
    else "none"
    end

    name = account.logo.blob.metadata["logo_name"] if key == account.logo_source
    [ t("accounts.logo_caption.#{key}"), name ].compact.join(" · ")
  end

  LogoOption = Data.define(:source, :src, :label, :detail, :title, :current)

  # Tiles of the logo picker: the icons found for the domain, the stored logo
  # while Brandfetch is shown instead, and Brandfetch when configured.
  # `source` is what Account#choose_logo receives when the form is saved.
  def account_logo_options(account, candidates)
    shows_stored = account.logo_automatic?

    options = candidates.map do |icon|
      LogoOption.new(
        source: icon.key,
        src: "data:#{icon.content_type};base64,#{Base64.strict_encode64(icon.body)}",
        label: t("accounts.logo_options.sources.#{icon.source}"),
        detail: t("accounts.logo_options.size", size: icon.size),
        title: icon.name,
        current: shows_stored && account.stored_logo?(icon.key, body: icon.body)
      )
    end

    if !shows_stored && account.stored_logo_url
      options.unshift(LogoOption.new(source: "stored", src: account.stored_logo_url, label: t("accounts.logo_options.stored"),
                                     detail: nil, title: nil, current: false))
    end

    if account.brandfetch_logo_url
      options << LogoOption.new(source: "brandfetch", src: account.brandfetch_logo_url, label: t("accounts.logo_options.sources.brandfetch"),
                                detail: nil, title: nil, current: !shows_stored || !account.logo.attached?)
    end

    options
  end
end
