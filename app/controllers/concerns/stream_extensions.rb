module StreamExtensions
  extend ActiveSupport::Concern

  COMPACT_VIEW_CONTEXTS = %w[account global].freeze
  FILTERED_REFERER_PATTERN = /q\[|search=|categories|merchants|tags|types|amount|status|start_date|end_date/.freeze

  def stream_redirect_to(path, notice: nil, alert: nil)
    custom_stream_redirect(path, notice: notice, alert: alert)
  end

  def stream_redirect_back_or_to(path, notice: nil, alert: nil)
    custom_stream_redirect(path, redirect_back: true, notice: notice, alert: alert)
  end

  # Explicit row-render context for compact turbo-stream replaces.
  # `view_ctx` is allowlisted ("account"/"global"); `is_filtered` distinguishes
  # an explicitly supplied false (key present) from a missing value (key
  # absent → referer fallback). Drawers (#show hidden fields) and updates
  # resolve through here so the two paths cannot disagree.
  def assign_compact_row_context
    @view_ctx, @is_filtered = resolve_compact_row_context
    assign_transactions_sort(transactions_sort_from_params_or_referer)
  end

  def resolve_compact_row_context
    view_ctx = params[:view_ctx].presence_in(COMPACT_VIEW_CONTEXTS) ||
      fallback_view_ctx_from_referer || "global"

    is_filtered = if params.key?(:is_filtered)
      ActiveModel::Type::Boolean.new.cast(params[:is_filtered])
    else
      fallback_filtered_from_referer
    end

    [ view_ctx, is_filtered ]
  end

  # A request made inside a turbo frame (such as the Add Account "modal" frame)
  # follows a plain redirect within the frame, so the page stays behind the
  # frame and its flash is never shown. Answer such requests with the frame
  # carrying a redirect stream action, which performs a full-page visit; other
  # requests get a normal redirect.
  def frame_redirect_to(path, notice: nil, alert: nil)
    return redirect_to(path, notice: notice, alert: alert) unless turbo_frame_request?

    flash[:notice] = notice if notice.present?
    flash[:alert] = alert if alert.present?

    render html: helpers.turbo_frame_tag(turbo_frame_request_id) {
      helpers.turbo_stream.action(:redirect, path)
    }
  end

  private
    # Legacy fallback for callers that do not (yet) send explicit params:
    # direct PATCH links, bookmarks, and the quick-edit badge before it was
    # updated. Params win whenever present.
    def fallback_view_ctx_from_referer
      referer = request.referer
      return nil if referer.blank?

      referer.include?("/accounts/") ? "account" : "global"
    end

    def fallback_filtered_from_referer
      !!request.referer&.match?(FILTERED_REFERER_PATTERN)
    end

    # Sorted by amount or name, the transactions page has no date groups and
    # each row shows its own date.
    def assign_transactions_sort(sort)
      @sort = sort.presence_in(Transaction::Search::SORTS)
      @list_without_date_groups = Transaction::Search::SORTS_WITHOUT_DATE_GROUPS.include?(@sort)
    end

    def transactions_sort_from_params_or_referer
      return params[:sort] if params[:sort].present?

      referer = URI.parse(request.referer.to_s)
      Rack::Utils.parse_query(referer.query)["sort"] if referer.path == transactions_path
    rescue URI::InvalidURIError
      nil
    end

    def custom_stream_redirect(path, redirect_back: false, notice: nil, alert: nil)
      flash[:notice] = notice if notice.present?
      flash[:alert] = alert if alert.present?

      # A request without a Referer (a no-referrer policy, a direct POST) goes
      # to the fallback rather than to a redirect with no target.
      redirect_target_url = redirect_back ? (request.referer.presence || path) : path
      render turbo_stream: turbo_stream.action(:redirect, redirect_target_url)
    end
end
