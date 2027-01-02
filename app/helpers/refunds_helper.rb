module RefundsHelper
  # Whether the drawer offers to link this transaction to a purchase: money
  # coming in, not linked yet, nothing that rules a link out, and a user with
  # Preview features who can edit its account. Used by the drawer and the
  # category picker.
  def offer_refund_link?(entry)
    return false unless entry.transaction? && preview_features_enabled?
    return false unless AccountPolicy.new(Current.user, entry.account).permits?(:write)

    transaction = entry.transaction
    !transaction.linked_refund? && transaction.refund_link_blocker(as: :refund).nil?
  end

  # The pending suggestion that this transaction refunds an earlier purchase,
  # when the user can see that purchase and write to both accounts, so they
  # can link it or turn it down. Nil otherwise.
  def refund_suggestion(entry)
    return unless entry.transaction?

    suggestion = entry.transaction.refund_as_inflow
    return unless suggestion&.pending?

    purchase = suggestion.purchase_entry
    return unless refund_counterpart_visible?(purchase)
    return unless [ entry.account, purchase.account ].all? { |account| AccountPolicy.new(Current.user, account).permits?(:write) }

    suggestion
  end

  # The dialog that links this refund: at the suggested purchase when there is
  # one, at the search otherwise.
  def refund_dialog_path(entry)
    suggestion = refund_suggestion(entry)
    return new_transaction_refund_path(entry) unless suggestion

    new_transaction_refund_path(entry, purchase_id: suggestion.purchase_entry.id)
  end

  # Unlinking changes both sides, so it needs write access to both accounts,
  # as RefundsController#destroy checks.
  def can_unlink_refund?(link)
    [ link.refund_entry, link.purchase_entry ].map(&:account).uniq
      .all? { |account| AccountPolicy.new(Current.user, account).permits?(:write) }
  end

  # The kinds the drawer sets with a toggle, each with its texts. A
  # transaction has one kind, so a refund is never also one-time. Marking
  # incoming money as a refund is a Preview feature; taking the mark off is
  # not. A refund linked to a purchase is unlinked first, in its own section.
  # Of a split, only the parts are marked: they are what counts.
  def transaction_kind_toggles(entry)
    transaction = entry.transaction
    return [] if entry.split_child? && !transaction.standard? && !transaction.refund?

    toggles = []
    unless transaction.refund? || entry.split_child?
      type = entry.amount.negative? ? t("transactions.form.income") : t("transactions.form.expense")
      toggles << { kind: "one_time", title: t("transactions.show.one_time_title", type: type), description: t("transactions.show.one_time_description") }
    end
    if entry.amount.negative? && !transaction.transfer? && !transaction.linked_refund? && (transaction.refund? || preview_features_enabled?) && !entry.split_parent?
      toggles << { kind: "refund", title: t("transactions.show.refund_kind_title"), description: t("transactions.show.refund_kind_description"), preview: !transaction.refund? }
    end
    toggles
  end

  # Title of the drawer's refund section, or nil when the transaction has no
  # confirmed refund link on either side.
  def refund_section_title(entry)
    if confirmed_refund_link(entry)
      t("transactions.refund.refund_title")
    elsif confirmed_purchase_refunds(entry).any?
      t("transactions.refund.purchase_title")
    end
  end

  # The confirmed link that makes this transaction a refund, or nil. Nil too
  # when the user can't see the purchase's account: to them the refund is
  # a refund with no purchase, as in their reports.
  def confirmed_refund_link(entry)
    return unless entry.transaction?

    link = entry.transaction.refund_as_inflow
    link if link&.confirmed? && refund_counterpart_visible?(link.purchase_entry)
  end

  # A purchase's confirmed refunds in accounts the user can see, oldest
  # first, with their entries.
  def confirmed_purchase_refunds(entry)
    return [] unless entry.transaction?

    entry.transaction.refunds_as_outflow.confirmed
      .includes(inflow_transaction: { entry: :account })
      .select { |link| refund_counterpart_visible?(link.refund_entry) }
      .sort_by { |link| [ link.refund_entry.date, link.created_at ] }
  end

  # "Date · account · category" under a transaction's name wherever a refund
  # link shows it; the category only when given.
  def refund_entry_details(entry, category: nil)
    [ l(entry.date, format: :long), entry.account.name, category&.name ].compact.join(" · ")
  end

  # Whether the entry has a refund link, confirmed or suggested, whose other
  # side the user can see.
  def refund_link_visible?(entry)
    txn = entry.transaction
    (txn.refund_as_inflow && refund_counterpart_visible?(txn.refund_as_inflow.purchase_entry)) ||
      txn.refunds_as_outflow.includes(inflow_transaction: :entry).any? { |link| refund_counterpart_visible?(link.refund_entry) }
  end

  # The accounts whose side of a refund link the user may see. A link shows
  # only when both sides are in them; otherwise each side shows as unlinked,
  # so nothing from the other account's transaction reaches the user.
  def refund_visible_account_ids
    @refund_visible_account_ids ||= (@accessible_account_ids || accessible_accounts.pluck(:id)).to_set
  end

  def refund_counterpart_visible?(entry)
    entry.present? && refund_visible_account_ids.include?(entry.account_id)
  end

  # What excluding does to a refund link, under the drawer's exclude toggle.
  # Only for a link the user can see, as everywhere else.
  def refund_exclude_note(entry)
    return unless entry.transaction?

    if confirmed_refund_link(entry)
      t("transactions.refund.exclude_refund_note")
    elsif confirmed_purchase_refunds(entry).any?
      t("transactions.refund.exclude_purchase_note")
    end
  end

  # The drawer's delete confirmation, which says when a refund link the user
  # can see goes too.
  def delete_transaction_confirm(entry)
    return CustomConfirm.for_noun_deletion("transaction") unless entry.transaction? && refund_link_visible?(entry)

    CustomConfirm.new(
      title: t("shared.custom_confirm.resource_deletion_title", resource: "Transaction"),
      body: t("transactions.refund.delete_body"),
      btn_text: t("shared.custom_confirm.resource_deletion_btn_text", resource: "Transaction"),
      destructive: true
    )
  end

  # [:refund, [link]], [:refunded, links] or nil, for a list row: the row's
  # side of its confirmed refund links, and the links. Uses the links the
  # transactions list loads for its page, and asks the row itself elsewhere.
  # Only links whose other side the user can see count.
  def refund_row_links(transaction)
    if @refund_links_by_inflow
      inflow = @refund_links_by_inflow[transaction.id]
      outflows = @refund_links_by_outflow[transaction.id]
    else
      inflow = transaction.refund_as_inflow if transaction.linked_refund?
      outflows = transaction.refunds_as_outflow.select(&:confirmed?)
    end
    return [ :refund, [ inflow ] ] if inflow && refund_counterpart_visible?(inflow.purchase_entry)

    outflows = Array(outflows).select { |link| refund_counterpart_visible?(link.refund_entry) }
    return [ :refunded, outflows ] if outflows.any?

    # A refund with no purchase, or with one the user can't see.
    [ :refund, [] ] if transaction.refund?
  end

  # What a list row shows for its refund links, or nil:
  #   state      :refund or :refunded
  #   text       the label under the amount
  #   net_cost   a refunded purchase's net cost (nil when a missing rate
  #              leaves it unknown)
  #   amount     what the row shows in place of its own amount, which is then
  #              struck through by the label: a purchase's net cost, or zero
  #              for a linked refund, which counts only through its purchase.
  #              Nil for a refund with no purchase: it counts on its own row
  #   heading    the hover card's title
  #   entries    the other side's entries, for the hover card, oldest first
  # The net cost counts only refunds that give money back now
  # (Refund#gives_back?). Worked out once per row and request.
  def refund_row_label(transaction)
    @refund_row_labels ||= {}
    return @refund_row_labels[transaction.id] if @refund_row_labels.key?(transaction.id)

    @refund_row_labels[transaction.id] = build_refund_row_label(transaction)
  end

  # What of the row's refund label goes into its cache key: everything the
  # label shows, so a rate that arrives, a share that changes or an edit on
  # the other side redraws the row.
  def refund_row_cache_key(transaction)
    label = refund_row_label(transaction)
    return unless label

    [ label[:state], label[:text], label[:amount].to_s, label[:net_cost].to_s,
      label[:entries].map { |other| [ other.cache_key_with_version, other.account.name ] } ]
  end

  # The amount a list row shows, signed as the list shows it: a refunded
  # purchase's net cost, zero for a linked refund, otherwise the entry's own.
  def entry_list_amount(entry)
    (refund_row_label(entry.entryable)&.dig(:amount) if entry.transaction?) || -entry.amount_money
  end

  # Turbo Stream replacements for the category cells of a purchase's linked
  # refunds, which show the purchase's category (Transaction#copy_category_to_refunds).
  # A refund row that isn't on the page is simply not found, so the streams
  # are harmless there.
  def refund_category_streams(purchase)
    # Only refunds the user can see: a stream's target names the transaction.
    refund_ids = purchase.refunds_as_outflow.confirmed.joins(inflow_transaction: :entry)
      .where(entries: { account_id: refund_visible_account_ids.to_a }).select(:inflow_transaction_id)
    refunds = Transaction.where(id: refund_ids)
      .includes(refund_as_inflow: { outflow_transaction: :category })
    refunds.flat_map do |refund|
      %w[mobile desktop].map do |variant|
        turbo_stream.replace(dom_id(refund, "category_menu_#{variant}"),
                             partial: "transactions/transaction_category",
                             locals: { transaction: refund, variant: variant })
      end + [
        turbo_stream.replace("category_name_mobile_#{refund.id}",
                             partial: "categories/category_name_mobile", locals: { transaction: refund })
      ]
    end
  end

  # Turbo Stream replacements for the list rows on the other side of this
  # entry's refund links, which show what it changed: a purchase its net cost,
  # a refund the purchase in its hover card. A row that isn't on the page is
  # simply not found. Compact rows show no refund label, so they get none.
  def refund_counterpart_row_streams(entry, grouped:, compact: false)
    return [] if compact || !entry.transaction?

    _state, links = refund_row_links(entry.transaction)
    Array(links).filter_map { |link| link.inflow_transaction_id == entry.entryable_id ? link.purchase_entry : link.refund_entry }.map do |other|
      turbo_stream.replace(dom_id(other), partial: "entries/entry", locals: { entry: other, in_split_group: in_split_group?(other, grouped) })
    end
  end

  # The purchase's label in the link dialog's confirm step: what it would read
  # once linked. Nil when a missing rate leaves the net cost unknown.
  def refund_preview_label(summary)
    return unless summary

    refunded_label_for(summary.net_cost)
  end

  private
    def build_refund_row_label(transaction)
      state, links = refund_row_links(transaction)
      return unless state

      if state == :refund && links.empty?
        { state:, text: t("transactions.transaction.refund"), net_cost: nil, amount: nil,
          heading: t("transactions.transaction.refund_unlinked_tooltip"), entries: [] }
      elsif state == :refund
        { state:, text: t("transactions.transaction.refund"), net_cost: nil,
          amount: Money.new(0, transaction.entry.currency),
          heading: t("transactions.transaction.refund_tooltip"), entries: [ links.first.purchase_entry ] }
      else
        net_cost = transaction.net_cost(links.select(&:gives_back?))
        refunds = links.sort_by { |link| [ link.refund_entry.date, link.created_at ] }
        { state:, text: refunded_label_for(net_cost), net_cost:,
          amount: (-net_cost if net_cost),
          heading: t("transactions.transaction.refunded_tooltip"), entries: refunds.map(&:refund_entry) }
      end
    end

    def refunded_label_for(net_cost)
      if net_cost.nil?
        t("transactions.transaction.refunded")
      elsif net_cost.zero?
        t("transactions.transaction.fully_refunded")
      else
        t("transactions.transaction.partly_refunded")
      end
    end
end
