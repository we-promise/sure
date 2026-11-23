class RecurringAllocationsController < ApplicationController
  include RecurringFeatureGuardable

  # A direct POST can name any entry this user can see. Reject the shapes the
  # picker never offers instead of quietly attaching a transfer, an inflow or
  # another account's charge to a bill.
  class IneligibleEntryError < StandardError; end

  before_action :ensure_recurring_enabled

  def create
    occurrence = find_occurrence(params[:recurring_occurrence_id])
    ensure_series_writable(occurrence)
    entry = find_entry(occurrence, params[:entry_id])
    paid_on = parse_paid_on(params[:paid_on])
    # A manual payment for a past cycle belongs to that cycle, not to the day
    # the form happened to be submitted. Today is still right for a cycle that
    # has not come due.
    paid_on ||= occurrence.due_on if entry.nil? && occurrence.due_on < Date.current

    RecurringTransaction::Allocator.new(occurrence).allocate!(
      entry: entry,
      amount: params[:amount].presence,
      paid_on: paid_on,
      categorize: annotatable?(entry)
    )

    redirect_with notice: t(".success")
  rescue IneligibleEntryError
    redirect_with alert: t("recurring_allocations.entry_not_eligible")
  rescue RecurringTransaction::Allocator::OverAllocationError,
         RecurringTransaction::Allocator::MissingRateError,
         ActiveRecord::RecordInvalid,
         ActiveRecord::RecordNotUnique,
         ArgumentError => e
    redirect_with alert: allocation_error_message(e)
  end

  def destroy
    allocation = find_allocation
    occurrence = allocation.recurring_occurrence
    ensure_series_writable(occurrence)

    RecurringTransaction::Allocator.new(occurrence).unallocate!(allocation, reject: true)

    redirect_with notice: t(".success")
  end

  def confirm
    allocation = find_allocation
    occurrence = allocation.recurring_occurrence
    ensure_series_writable(occurrence)

    RecurringTransaction::Allocator.new(occurrence).confirm_suggestion!(allocation, categorize: annotatable?(allocation.entry))

    redirect_with_return notice: t(".success")
  end

  def reject
    allocation = find_allocation
    occurrence = allocation.recurring_occurrence
    ensure_series_writable(occurrence)

    RecurringTransaction::Allocator.new(occurrence).reject_suggestion!(allocation)

    redirect_with_return notice: t(".success")
  end

  private
    # Active Record casts an unparseable date to nil, and a nil paid_on records
    # the payment as today. Parsing here raises Date::Error (an ArgumentError),
    # which the create rescue turns into the invalid-allocation message.
    def parse_paid_on(raw)
      return nil if raw.blank?

      Date.iso8601(raw.to_s)
    end

    # Reading a shared bill is fine; changing its payment state is not. Sharing
    # is per account, so a read-only account share must not mutate. Accountless
    # series carry no account gate.
    def ensure_series_writable(occurrence)
      series = occurrence.recurring_transaction
      return if series.account_id.nil?
      return if Account.writable_by(Current.user).where(id: series.account_id).exists?

      raise ActiveRecord::RecordNotFound
    end

    # Linking only needs read access to the transaction; setting its category
    # needs the right to annotate it.
    def annotatable?(entry)
      entry.nil? || Current.annotatable_entries.exists?(id: entry.id)
    end

    def find_allocation
      RecurringAllocation
        .joins(recurring_occurrence: :recurring_transaction)
        .where(recurring_occurrences: { family_id: Current.family.id })
        .merge(RecurringTransaction.accessible_by(Current.user))
        .find(params[:id])
    end

    # Queue actions come from the Bills page and should land back there. The
    # same-host referer check lives in RecurringFeatureGuardable#safe_return_path.
    def redirect_with_return(notice:)
      flash[:notice] = notice
      target = safe_return_path(fallback: bills_path)

      respond_to do |format|
        format.html { redirect_to target }
        format.turbo_stream { render turbo_stream: turbo_stream.action(:redirect, target) }
      end
    end

    def find_occurrence(id)
      Current.family.recurring_occurrences
             .joins(:recurring_transaction)
             .merge(RecurringTransaction.accessible_by(Current.user))
             .find(id)
    end

    # Scoped to what this user can see: sharing is per account, so a family
    # scope alone would let a member pay with another account's transaction.
    # Then held to the same filters the picker applies, because a crafted POST
    # must not be able to bypass them.
    def find_entry(occurrence, entry_id)
      return nil if entry_id.blank?

      entry = Current.accessible_entries.find(entry_id)
      ensure_entry_linkable!(occurrence, entry)
      entry
    end

    def ensure_entry_linkable!(occurrence, entry)
      series = occurrence.recurring_transaction
      transaction = entry.entryable

      eligible =
        transaction.is_a?(Transaction) &&
        (!entry.excluded || entry.split_parent?) &&
        entry.currency == occurrence.currency &&
        (series.transfer? || !transaction.kind.in?(Transaction::TRANSFER_KINDS)) &&
        (series.account_id.blank? || entry.account_id == series.account_id) &&
        (series.amount.negative? ? entry.amount.negative? : entry.amount.positive?)

      raise IneligibleEntryError unless eligible
    end

    def allocation_error_message(error)
      case error
      # The subclasses before OverAllocationError, which would otherwise claim
      # them.
      when RecurringTransaction::Allocator::AlreadyAllocatedError,
           ActiveRecord::RecordNotUnique then t("recurring_allocations.already_allocated")
      when RecurringTransaction::Allocator::EntryExhaustedError then t("recurring_allocations.entry_exhausted")
      when RecurringTransaction::Allocator::SplitCounterpartAllocatedError then t("recurring_allocations.split_counterpart_allocated")
      when RecurringTransaction::Allocator::OverAllocationError then t("recurring_allocations.over_allocation")
      when RecurringTransaction::Allocator::MissingRateError then t("recurring_allocations.missing_rate")
      else t("recurring_allocations.invalid")
      end
    end

    # Back to the worklist, not the occurrence: a plain GET of
    # recurring_occurrence_path renders the settings layout, which already emits
    # an empty <turbo-frame id="drawer">, so the page would carry two frames
    # sharing one id. See the two-frames trap in
    # RecurringTransactionsController#edit.
    def redirect_with(notice: nil, alert: nil)
      flash[:notice] = notice if notice
      flash[:alert] = alert if alert
      target = bills_path

      respond_to do |format|
        format.html { redirect_to target }
        format.turbo_stream { render turbo_stream: turbo_stream.action(:redirect, target) }
      end
    end
end
