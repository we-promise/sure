class SimplefinItemsController < ApplicationController
  include SimplefinItems::MapsHelper
  before_action :set_simplefin_item, only: [ :show, :edit, :update, :destroy, :sync, :balances, :setup_accounts, :complete_account_setup, :dismiss_replacement_suggestion ]
  before_action :require_admin!, only: [ :new, :create, :select_existing_account, :link_existing_account, :edit, :update, :destroy, :sync, :balances, :setup_accounts, :complete_account_setup, :dismiss_replacement_suggestion ]

  def index
    @simplefin_items = Current.family.simplefin_items.active.ordered
    render layout: "settings"
  end

  def show
  end

  def edit
    # For SimpleFin, editing means providing a new setup token to replace expired access
    @simplefin_item.setup_token = nil # Clear any existing setup token
  end

  def update
    setup_token = simplefin_params[:setup_token]

    return render_error(t(".errors.blank_token"), context: :edit) if setup_token.blank?

    begin
      # Validate the token's claim URL (shape and address) early so the user
      # gets immediate feedback; the job claims it later.
      Provider::Simplefin.new.validate_setup_token!(setup_token)

      # Updating a SimpleFin connection can involve network retries/backoff and account import.
      # Do it asynchronously so web requests aren't blocked by retry sleeps.
      SimplefinConnectionUpdateJob.perform_later(
        family_id: Current.family.id,
        old_simplefin_item_id: @simplefin_item.id,
        setup_token: setup_token
      )

      if turbo_frame_request?
        flash.now[:notice] = t(".success")
        render turbo_stream: Array(flash_notification_stream_items)
      else
        redirect_to accounts_path, notice: t(".success"), status: :see_other
      end
    rescue ArgumentError, URI::InvalidURIError
      render_error(t(".errors.invalid_token"), setup_token, context: :edit)
    rescue Provider::Simplefin::SimplefinError => e
      error_message = case e.error_type
      when :token_compromised
        t(".errors.token_compromised")
      when :invalid_url
        t(".errors.invalid_token")
      else
        t(".errors.update_failed", message: e.message)
      end
      render_error(error_message, setup_token, context: :edit)
    rescue => e
      Rails.logger.error("SimpleFin connection update error: #{e.message}")
      render_error(t(".errors.unexpected"), setup_token, context: :edit)
    end
  end

  def new
    @simplefin_item = Current.family.simplefin_items.build
  end

  def create
    setup_token = simplefin_params[:setup_token]

    return render_error(t(".errors.blank_token")) if setup_token.blank?

    begin
      @simplefin_item = Current.family.create_simplefin_item!(
        setup_token: setup_token,
        item_name: "SimpleFIN Connection"
      )

      redirect_to accounts_path, notice: t(".success"), status: :see_other
    rescue ArgumentError, URI::InvalidURIError
      render_error(t(".errors.invalid_token"), setup_token)
    rescue Provider::Simplefin::SimplefinError => e
      error_message = case e.error_type
      when :token_compromised
        t(".errors.token_compromised")
      when :invalid_url
        t(".errors.invalid_token")
      else
        t(".errors.create_failed", message: e.message)
      end
      render_error(error_message, setup_token)
    rescue => e
      Rails.logger.error("SimpleFin connection error: #{e.message}")
      render_error(t(".errors.unexpected"), setup_token)
    end
  end

  def destroy
    # Ensure we detach provider links and legacy associations before scheduling deletion
    begin
      @simplefin_item.unlink_all!(dry_run: false)
    rescue => e
      Rails.logger.warn("SimpleFin unlink during destroy failed: #{e.class} - #{e.message}")
    end
    @simplefin_item.destroy_later
    redirect_to accounts_path, notice: t(".success"), status: :see_other
  end

  def sync
    unless @simplefin_item.syncing?
      @simplefin_item.sync_later
    end

    respond_to do |format|
      format.html { redirect_back_or_to accounts_path }
      format.json { head :ok }
    end
  end

  # Marks one replacement-suggestion as dismissed so the banner stops showing
  # for that specific (dormant, active) pair. Composite key lets us suppress
  # just one option if a dormant card has multiple candidates, without hiding
  # the others. Dismissals are persisted on the latest sync's sync_stats; a
  # fresh sync emits new suggestions with fresh dismissal state.
  def dismiss_replacement_suggestion
    dormant_sfa_id = params.require(:dormant_sfa_id)
    active_sfa_id = params.require(:active_sfa_id)
    dismissal_key = "#{dormant_sfa_id}:#{active_sfa_id}"
    sync = @simplefin_item.syncs.order(created_at: :desc).first

    if sync
      stats = sync.sync_stats.is_a?(Hash) ? sync.sync_stats.dup : {}
      dismissed = Array(stats["dismissed_replacement_suggestions"])
      stats["dismissed_replacement_suggestions"] = (dismissed + [ dismissal_key ]).uniq
      sync.update!(sync_stats: stats)
    end

    redirect_back_or_to accounts_path,
      notice: t(".dismissed")
  end

  # Starts a balances-only sync for this SimpleFin item
  def balances
    # Create a Sync and enqueue it to run asynchronously with a runtime-only flag
    # data marks it so Sync.joinable never folds a full sync request into it
    sync = @simplefin_item.syncs.create!(status: :pending, data: { "balances_only" => true })
    SyncJob.perform_later(sync, balances_only: true)

    respond_to do |format|
      format.html { redirect_back_or_to accounts_path }
      format.json { render json: { ok: true, sync_id: sync.id } }
    end
  end

  def setup_accounts
    # Only show unlinked accounts - check both legacy FK and AccountProvider
    @simplefin_accounts = @simplefin_item.simplefin_accounts
      .left_joins(:account, :account_provider)
      .where(accounts: { id: nil }, account_providers: { id: nil })
    @account_type_options = [
      [ "Skip this account", "skip" ],
      [ "Checking or Savings Account", "Depository" ],
      [ "Credit Card", "CreditCard" ],
      [ "Investment Account", "Investment" ],
      [ "Crypto Account", "Crypto" ],
      [ "Loan or Mortgage", "Loan" ],
      [ "Other Asset", "OtherAsset" ]
    ]

    # Compute UI-only suggestions (preselect only when high confidence)
    @inferred_map = {}
    @simplefin_accounts.each do |sfa|
      holdings = sfa.raw_holdings_payload.presence || sfa.raw_payload.to_h["holdings"]
      institution_name = nil
      begin
        od = sfa.org_data
        institution_name = od["name"] if od.is_a?(Hash)
      rescue
        institution_name = nil
      end
      inf = Simplefin::AccountTypeMapper.infer(
        name: sfa.name,
        holdings: holdings,
        extra: sfa.extra,
        balance: sfa.current_balance,
        available_balance: sfa.available_balance,
        institution: institution_name
      )
      @inferred_map[sfa.id] = { type: inf.accountable_type, subtype: inf.subtype, confidence: inf.confidence }
    end

    # Subtype options for each account type
    @subtype_options = {
      "Depository" => {
        label: "Account Subtype:",
        options: Depository::SUBTYPES.map { |k, v| [ v[:long], k ] }
      },
      "CreditCard" => {
        label: "",
        options: [],
        message: "Credit cards will be automatically set up as credit card accounts."
      },
      "Investment" => {
        label: "Investment Type:",
        options: Investment::SUBTYPES.map { |k, v| [ v[:long], k ] }
      },
      "Loan" => {
        label: "Loan Type:",
        options: Loan::SUBTYPES.map { |k, v| [ v[:long], k ] }
      },
      "Crypto" => {
        label: nil,
        options: [],
        message: "Crypto accounts track cryptocurrency holdings."
      },
      "OtherAsset" => {
        label: nil,
        options: [],
        message: "No additional options needed for Other Assets."
      }
    }

    # Detect stale accounts: linked in DB but no longer in upstream SimpleFin API.
    # Only those the user may act on are offered, since complete_account_setup
    # refuses delete and move on the rest.
    stale_simplefin_accounts = detect_stale_simplefin_accounts
    @stale_simplefin_accounts = stale_simplefin_accounts.select { |sfa| stale_account_actionable?(sfa) }
    if @stale_simplefin_accounts.any?
      # Build list of target accounts for "move transactions to" dropdown
      # Only show accounts from this SimpleFin connection that the user can
      # write, since complete_account_setup refuses the rest, and none that is
      # stale, including those not offered as a source above.
      stale_account_ids = stale_simplefin_accounts.map { |sfa| sfa.current_account&.id }.compact
      @target_accounts = @simplefin_item.accounts
        .reject { |acct| stale_account_ids.include?(acct.id) }
        .select { |acct| writable_account_ids.include?(acct.id) }
        .sort_by(&:name)
    end
  end

  def complete_account_setup
    account_types = params[:account_types] || {}
    account_subtypes = params[:account_subtypes] || {}
    stale_account_actions = permitted_stale_account_actions

    # Update sync start date from form
    if params[:sync_start_date].present?
      @simplefin_item.update!(sync_start_date: params[:sync_start_date])
    end

    # Process stale account actions first
    stale_results = process_stale_account_actions(stale_account_actions)
    stale_action_errors = stale_results[:errors] || []

    # Valid account types for this provider (plus Crypto and OtherAsset which SimpleFIN UI allows)
    valid_types = Provider::SimplefinAdapter.supported_account_types + [ "Crypto", "OtherAsset" ]

    created_accounts = []
    skipped_count = 0

    account_types.each do |simplefin_account_id, selected_type|
      # Skip accounts marked as "skip"
      if selected_type == "skip" || selected_type.blank?
        skipped_count += 1
        next
      end

      # Validate account type is supported
      unless valid_types.include?(selected_type)
        Rails.logger.warn("Invalid account type '#{selected_type}' submitted for SimpleFIN account #{simplefin_account_id}")
        next
      end

      # Find account - scoped to this item to prevent cross-item manipulation
      simplefin_account = @simplefin_item.simplefin_accounts.find_by(id: simplefin_account_id)
      unless simplefin_account
        Rails.logger.warn("SimpleFIN account #{simplefin_account_id} not found for item #{@simplefin_item.id}")
        next
      end

      selected_subtype = account_subtypes[simplefin_account_id]

      # Default subtype for CreditCard since it only has one option
      selected_subtype = "credit_card" if selected_type == "CreditCard" && selected_subtype.blank?

      # Create account with user-selected type and subtype, unless it is already
      # linked, either way. That is read under the row lock, so an overlapping
      # submission waits here and then finds the account this one created, or no
      # row at all if this one removed it.
      account = SimplefinAccount.transaction do
        simplefin_account = @simplefin_item.simplefin_accounts.lock.find_by(id: simplefin_account_id)
        next if simplefin_account.nil? || simplefin_account.current_account.present?

        Account.create_from_simplefin_account(
          simplefin_account,
          selected_type,
          selected_subtype
        ).tap do |created|
          simplefin_account.update!(account: created)
          # Also create AccountProvider for consistency with the new linking
          # system, before a relink waiting for the lock can link it elsewhere.
          simplefin_account.ensure_account_provider!
        end
      end
      unless account
        Rails.logger.info("SimpleFIN account #{simplefin_account_id} already linked or removed, skipping")
        next
      end

      created_accounts << account
    end

    # Clear pending status and mark as complete
    @simplefin_item.update!(pending_account_setup: false)

    # Trigger a sync to process the imported SimpleFin data (transactions and holdings)
    @simplefin_item.sync_later if created_accounts.any?

    # Set appropriate flash message
    if created_accounts.any?
      flash[:notice] = t(".success", count: created_accounts.count)
    elsif skipped_count > 0
      flash[:notice] = t(".all_skipped")
    else
      flash[:notice] = t(".no_accounts")
    end

    # Add stale account results to flash
    if stale_results[:deleted] > 0 || stale_results[:moved] > 0
      stale_message = t(".stale_accounts_processed", deleted: stale_results[:deleted], moved: stale_results[:moved])
      flash[:notice] = [ flash[:notice], stale_message ].compact.join(" ")
    end

    # Warn about any stale account action failures
    if stale_action_errors.any?
      flash[:alert] = t(".stale_accounts_errors", count: stale_action_errors.size)
    end
    if turbo_frame_request?
      # Recompute data needed by Accounts#index partials
      @manual_accounts = Account.uncached {
        Current.family.accounts
          .visible_manual_for(Current.user)
          .order(:name)
          .to_a
      }
      @simplefin_items = Current.family.simplefin_items.ordered.includes(:syncs)
      build_simplefin_maps_for(@simplefin_items)

      manual_accounts_stream = if @manual_accounts.any?
        turbo_stream.update(
          "manual-accounts",
          partial: "accounts/index/manual_accounts",
          locals: { accounts: @manual_accounts }
        )
      else
        turbo_stream.replace("manual-accounts", view_context.tag.div(id: "manual-accounts"))
      end

      render turbo_stream: [
        manual_accounts_stream,
        # Admin-only action (require_admin!), so the card lists every account.
        turbo_stream.replace(
          ActionView::RecordIdentifier.dom_id(@simplefin_item),
          partial: "simplefin_items/simplefin_item",
          locals: { simplefin_item: @simplefin_item, visible_accounts: @simplefin_item.accounts }
        )
      ] + Array(flash_notification_stream_items)
    else
      redirect_to accounts_path, status: :see_other
    end
  end

  def select_existing_account
    @account = Current.user.accessible_accounts.find(params[:account_id])
    return unless require_linkable_account!(@account)

    # Allow explicit relinking by listing all available SimpleFIN accounts for the family.
    # The UI will surface the current mapping (if any), and the action will move the link.
    @available_simplefin_accounts = Current.family.simplefin_items
      .includes(simplefin_accounts: [ :account, { account_provider: :account } ])
      .flat_map(&:simplefin_accounts)
      # After provider setup, SFAs may already have an AccountProvider (linked to the freshly
      # created duplicate accounts). During relink, we need to show those SFAs until the legacy
      # link (`Account.simplefin_account_id`) has been cleared.
      #
      # Eligibility rule:
      # - Show SFAs that are still legacy-linked (`sfa.account.present?`) => candidates to move.
      # - Show SFAs that are fully unlinked (no legacy account and no account_provider) => candidates to link.
      # - Hide SFAs that are linked via AccountProvider but no longer legacy-linked => already relinked.
      # - Never offer (or name) a link held by an account the user cannot write.
      .select { |sfa| (sfa.account.present? || sfa.account_provider.nil?) && relinkable_by_current_user?(sfa) }
      .sort_by { |sfa| sfa.updated_at || sfa.created_at }
      .reverse

    # Always render a modal: either choices or a helpful empty-state
    render :select_existing_account, layout: false
  end

  def link_existing_account
    @account = Current.user.accessible_accounts.find(params[:account_id])
    return unless require_linkable_account!(@account)

    simplefin_account = SimplefinAccount.find(params[:simplefin_account_id])

    # Cross-provider guard: we only support swapping SimpleFIN-to-SimpleFIN links
    # here. If @account is linked to a different provider type (Plaid, Binance,
    # etc.), require explicit unlink first so users don't silently lose
    # cross-provider data. Same-provider relinks (e.g., Citi fraud replacement
    # swapping to a new card sfa) are now allowed below.
    has_foreign_provider = @account.account_providers
      .where.not(provider_type: "SimplefinAccount").exists? ||
      @account.plaid_account_id.present?
    if has_foreign_provider
      flash[:alert] = t("simplefin_items.link_existing_account.errors.different_provider")
      if turbo_frame_request?
        return render turbo_stream: Array(flash_notification_stream_items)
      else
        return redirect_to account_path(@account), alert: flash[:alert]
      end
    end

    # Verify the SimpleFIN account belongs to this family's SimpleFIN items
    unless Current.family.simplefin_items.include?(simplefin_account.simplefin_item)
      flash[:alert] = t("simplefin_items.link_existing_account.errors.invalid_simplefin_account")
      if turbo_frame_request?
        render turbo_stream: Array(flash_notification_stream_items)
      else
        redirect_to account_path(@account), alert: flash[:alert]
      end
      return
    end

    # The relink below clears the legacy FK on the account holding it, moves
    # the AccountProvider off its account and may queue that account for deletion.
    return unless require_relinkable_provider_account!(simplefin_account, @account)

    orphaned_account = nil
    # Every SimpleFIN link but the one being assigned, skipped so it is not
    # deleted and then recreated.
    outgoing_links = @account.account_providers.where(provider_type: "SimplefinAccount")
      .where.not(provider_id: simplefin_account.id)
    outgoing_ids = outgoing_links.pluck(:provider_id)

    # Relink behavior: detach any legacy link and point provider link at the chosen account
    begin
      relinked = SimplefinAccount.transaction do
        # A relink locks the SimpleFIN account it moves and the one it detaches.
        # Taking both in one statement, in id order, makes two relinks that cross
        # (each taking the other's) wait in turn instead of deadlocking.
        lock_simplefin_accounts!([ simplefin_account.id, *outgoing_ids ])

        relinking(simplefin_account, @account) do
          # Detach @account's EXISTING SimpleFIN link (if any) before attaching the
          # new one. This is the fraud-replacement path: user is swapping from
          # sfa_old (dead card) to sfa_new (replacement). An account holds one
          # SimpleFIN link at most, and the old sfa's data must stop flowing in.
          #
          # Read again under the locks: since the read above another relink may
          # have moved the old link to a different account, which keeps it, or
          # linked @account to another SimpleFIN account. That one is locked too,
          # which can take rows out of id order; a deadlock that follows is
          # answered below. relinking's lock! reloads, which already clears the
          # query cache; reading uncached keeps this from depending on that.
          late_ids = AccountProvider.uncached { outgoing_links.pluck(:provider_id) } - outgoing_ids
          lock_simplefin_accounts!(late_ids)
          outgoing_links.find_each(&:destroy)
          @account.update!(simplefin_account_id: nil) if @account.simplefin_account_id.present?

          # Clear legacy association if present (Account.simplefin_account_id)
          if (legacy_account = simplefin_account.account)
            legacy_account.update!(simplefin_account_id: nil)
          end

          # Upsert the AccountProvider mapping deterministically
          ap = AccountProvider.find_or_initialize_by(provider: simplefin_account)
          previous_account = ap.account
          ap.account_id = @account.id
          ap.save!

          # If the provider was previously linked to a different account in this family,
          # and that account is now orphaned, quietly disable it so it disappears from the
          # visible manual list. This mirrors the unified flow expectation that the provider
          # follows the chosen account.
          if previous_account && previous_account.id != @account.id && previous_account.family_id == @account.family_id
            begin
              previous_account.reload
              # Only hide if the previous account is truly orphaned (no other provider links)
              if previous_account.account_providers.none?
                # Disabled accounts still appear (greyed-out) in the manual list; for relink
                # consolidation we want the duplicate to disappear from the UI.
                # Use the app's standard deletion path (async) so the "pending_deletion" state
                # remains truthful in the UI.
                orphaned_account = previous_account if previous_account.may_mark_for_deletion? && deletable_by_current_user?(previous_account)
              else
                Rails.logger.info("Skipped disabling account ##{previous_account.id} after relink because it still has active provider links")
              end
            rescue => e
              Rails.logger.warn("Failed disabling-orphan check for account ##{previous_account&.id}: #{e.class} - #{e.message}")
            end
          end
        end
      end
    rescue ActiveRecord::Deadlocked
      flash[:alert] = t("simplefin_items.link_existing_account.errors.busy")
      if turbo_frame_request?
        return render turbo_stream: Array(flash_notification_stream_items)
      else
        return redirect_to account_path(@account), alert: flash[:alert]
      end
    end
    return unless relinked

    # Queue the orphan for deletion only after the relink commits. destroy_later
    # pushes DestroyJob only once every open transaction commits, so called in
    # the block above, an enqueue error would leave it from the commit, past
    # the rescue inside it.
    begin
      orphaned_account&.destroy_later
    rescue => e
      Rails.logger.warn("Failed disabling-orphan check for account ##{orphaned_account.id}: #{e.class} - #{e.message}")
    end

    if turbo_frame_request?
      # Reload the item to ensure associations are fresh
      simplefin_account.reload
      item = simplefin_account.simplefin_item
      item.reload

      # Recompute data needed by Accounts#index partials
      @manual_accounts = Account.uncached {
        Current.family.accounts
          .visible_manual_for(Current.user)
          .order(:name)
          .to_a
      }
      @simplefin_items = Current.family.simplefin_items.ordered.includes(:syncs)
      build_simplefin_maps_for(@simplefin_items)

      flash[:notice] = t("simplefin_items.link_existing_account.success")
      @account.reload
      manual_accounts_stream = if @manual_accounts.any?
        turbo_stream.update(
          "manual-accounts",
          partial: "accounts/index/manual_accounts",
          locals: { accounts: @manual_accounts }
        )
      else
        turbo_stream.replace("manual-accounts", view_context.tag.div(id: "manual-accounts"))
      end

      render turbo_stream: [
        # Optimistic removal of the specific account row if it exists in the DOM
        turbo_stream.remove(ActionView::RecordIdentifier.dom_id(@account)),
        manual_accounts_stream,
        # Admin-only action (require_admin!), so the card lists every account.
        turbo_stream.replace(
          ActionView::RecordIdentifier.dom_id(item),
          partial: "simplefin_items/simplefin_item",
          locals: { simplefin_item: item, visible_accounts: item.accounts }
        ),
        turbo_stream.replace("modal", view_context.turbo_frame_tag("modal"))
      ] + Array(flash_notification_stream_items)
    else
      redirect_to accounts_path(cache_bust: SecureRandom.hex(6)), notice: t("simplefin_items.link_existing_account.success"), status: :see_other
    end
  end


  private

    def set_simplefin_item
      @simplefin_item = Current.family.simplefin_items.find(params[:id])
    end

    def simplefin_params
      params.require(:simplefin_item).permit(:setup_token, :sync_start_date)
    end

    def permitted_stale_account_actions
      return {} unless params[:stale_account_actions].is_a?(ActionController::Parameters)

      # Permit the nested structure: stale_account_actions[simplefin_account_id][action|target_account_id]
      params[:stale_account_actions].to_unsafe_h.each_with_object({}) do |(simplefin_account_id, action_params), result|
        next unless simplefin_account_id.present? && action_params.is_a?(Hash)

        # Validate simplefin_account_id is a valid UUID format to prevent injection
        next unless simplefin_account_id.to_s.match?(/\A[0-9a-f-]+\z/i)

        permitted = {}
        permitted[:action] = action_params[:action] if %w[delete move skip].include?(action_params[:action])
        permitted[:target_account_id] = action_params[:target_account_id] if action_params[:target_account_id].present?

        result[simplefin_account_id] = permitted if permitted[:action].present?
      end
    end

    def render_error(message, setup_token = nil, context: :new)
      if context == :edit
        # Keep the persisted record and assign the token for re-render
        @simplefin_item.setup_token = setup_token if @simplefin_item
      else
        @simplefin_item = Current.family.simplefin_items.build(setup_token: setup_token)
      end
      @error_message = message

      # The Bank sync panel and the new-connection modal send the same Turbo
      # request, so the panel marks its form. The modals render their template,
      # which the edit modal's frame picks out of the response.
      if provider_panel_form?
        render_provider_panel("simplefin", alert: message)
      else
        render context, status: :unprocessable_entity
      end
    end

    # Detect stale SimpleFin accounts: linked in DB but no longer in upstream API
    def detect_stale_simplefin_accounts
      # Get upstream account IDs from the last sync's raw_payload
      raw_payload = @simplefin_item.raw_payload
      return [] if raw_payload.blank?

      upstream_ids = raw_payload.with_indifferent_access[:accounts]&.map { |a| a[:id].to_s } || []
      return [] if upstream_ids.empty?

      # Find SimplefinAccounts that are linked but not in upstream
      @simplefin_item.simplefin_accounts
        .includes(:account, account_provider: :account)
        .select { |sfa| sfa.current_account.present? && !upstream_ids.include?(sfa.account_id) }
    end

    # Both stale actions destroy the account the SimpleFIN account names, which
    # AccountPolicy#destroy? reserves for its owner, and destroying the
    # SimpleFIN account unlinks every account holding it, so each of those
    # needs write access as for a relink. A move's target is checked on its own.
    def stale_account_actionable?(simplefin_account)
      deletable_by_current_user?(simplefin_account.current_account) && relinkable_by_current_user?(simplefin_account)
    end

    # Locks SimpleFIN account rows in one statement, in id order. Rows that no
    # longer exist are skipped.
    def lock_simplefin_accounts!(ids)
      SimplefinAccount.where(id: ids).order(:id).lock.pluck(:id) if ids.any?
    end

    # Process user-selected actions for stale accounts
    def process_stale_account_actions(stale_actions)
      results = { deleted: 0, moved: 0, skipped: 0, errors: [] }
      return results if stale_actions.blank?

      # A move must not put entries into a stale account, nor into one this
      # request has already acted on: either may be deleted, entries and all.
      unavailable_target_ids = detect_stale_simplefin_accounts.filter_map { |sfa| sfa.current_account&.id }.to_set

      stale_actions.each do |simplefin_account_id, action_params|
        action = action_params[:action]
        next if action.blank? || action == "skip"

        sfa = @simplefin_item.simplefin_accounts.find_by(id: simplefin_account_id)
        next unless sfa

        # A relink can move the SimpleFIN account to another holder at any
        # moment, so the source and its holders are read and authorized under
        # the row lock relinking takes, and it is held until they are destroyed.
        moved_to = nil
        SimplefinAccount.transaction do
          begin
            sfa.lock!
          rescue ActiveRecord::RecordNotFound
            # An overlapping submission removed it first.
            next
          end
          # An earlier action may have loaded these before this one's wait.
          @writable_account_ids = nil

          account = sfa.current_account
          next unless account

          unless stale_account_actionable?(sfa)
            results[:errors] << { account: account.name, action: action }
            next
          end
          unavailable_target_ids << account.id

          case action
          when "delete"
            if handle_stale_account_delete(sfa, account)
              results[:deleted] += 1
            else
              results[:errors] << { account: account.name, action: "delete" }
            end
          when "move"
            target_account_id = action_params[:target_account_id]
            moved_to = handle_stale_account_move(sfa, account, target_account_id, unavailable_target_ids) if target_account_id.present?
            results[:errors] << { account: account.name, action: "move" } unless moved_to
          else
            results[:skipped] += 1
          end
        end

        # The sync is queued when the transaction it is asked for in commits, so
        # it is asked for out here, where its error can be caught.
        if moved_to
          if sync_after_stale_move(moved_to)
            results[:moved] += 1
          else
            results[:errors] << { account: moved_to.name, action: "move" }
          end
        end
      end

      results
    end

    def handle_stale_account_delete(simplefin_account, account)
      ActiveRecord::Base.transaction(requires_new: true) do
        # Destroy the Account (cascades to entries/holdings)
        account.destroy!
        # Destroy the SimplefinAccount
        simplefin_account.destroy!
      end
      true
    rescue => e
      Rails.logger.error("Failed to delete stale account: #{e.class} - #{e.message}")
      false
    end

    # The account the entries were moved to, or nil when they were not.
    def handle_stale_account_move(simplefin_account, source_account, target_account_id, unavailable_target_ids)
      target_account = @simplefin_item.accounts.find { |acct| acct.id.to_s == target_account_id.to_s }
      return unless target_account && writable_account_ids.include?(target_account.id)
      return if unavailable_target_ids.include?(target_account.id)

      ActiveRecord::Base.transaction(requires_new: true) do
        # Nothing can be added to the source while it's emptied: destroying it
        # below would delete a grant saved after the grants were moved.
        source_account.lock!

        # Handle transfers that would become invalid after moving entries.
        # Transfers linking source entries to target entries would end up with both
        # entries in the same account, violating transfer_has_different_accounts validation.
        source_entry_ids = source_account.entries.pluck(:id)
        target_entry_ids = target_account.entries.pluck(:id)

        if source_entry_ids.any? && target_entry_ids.any?
          # Find and destroy transfers between source and target accounts
          # Use find_each + destroy! to invoke Transfer's custom destroy! callbacks
          # which reset transaction kinds to "standard"
          Transfer.where(inflow_transaction_id: source_entry_ids, outflow_transaction_id: target_entry_ids)
            .or(Transfer.where(inflow_transaction_id: target_entry_ids, outflow_transaction_id: source_entry_ids))
            .find_each(&:destroy!)
        end

        # Move all entries to target account
        source_account.entries.update_all(account_id: target_account.id)

        # Grants go through validation: a target that can't hold one stops the
        # move, rather than losing it with the source account.
        source_account.equity_grants.find_each { |grant| grant.update!(account: target_account) }

        # Destroy the now-empty source account
        source_account.destroy!
        # Destroy the SimplefinAccount
        simplefin_account.destroy!
      end

      target_account
    rescue => e
      Rails.logger.error("Failed to move transactions from stale account: #{e.class} - #{e.message}")
      nil
    end

    # Recalculates the balances of the account the entries were moved to.
    def sync_after_stale_move(account)
      account.sync_later
      true
    rescue => e
      Rails.logger.error("Failed to sync the account a stale account's transactions moved to: #{e.class} - #{e.message}")
      false
    end
end
