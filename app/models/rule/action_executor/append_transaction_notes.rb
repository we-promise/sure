class Rule::ActionExecutor::AppendTransactionNotes < Rule::ActionExecutor
  def label
    I18n.t("rules.action_executors.append_transaction_notes")
  end

  def type
    "text"
  end

  def options
    nil
  end

  # Appended lines add up like tags: several appending rules may each add
  # their line. A rule above that replaces the notes still wins, and an
  # append keeps replacing rules further down away (see SetTransactionNotes).
  def claimed_attributes
    [ :appended_notes ]
  end

  def blocking_attributes
    [ :notes ]
  end

  # A blank value changes nothing, so it must not keep note rules below away.
  def actionable?(value)
    value.to_s.strip.present?
  end

  # Adds the text as a new line. Rules run again on every sync, so a line is
  # only added when no line of the notes already equals it; otherwise the notes
  # would grow every night. A value with several lines (API, imports) is
  # checked line by line, so it converges the same way.
  def execute(transaction_scope, value: nil, ignore_attribute_locks: false, rule_run: nil, &on_modified)
    lines = value.to_s.lines.map(&:strip).reject(&:blank?).uniq
    return 0 if lines.empty?

    scope = transaction_scope.with_entry
    unless ignore_attribute_locks
      # Notes live on Entry, so check entries.locked_attributes
      scope = scope.where.not(
        Arel.sql("entries.locked_attributes ? 'notes'")
      )
    end

    count_modified_resources(scope, on_modified:) do |txn|
      # with_entry only joins, so the entry loads here and is nil when it was
      # deleted since the scope was loaded: nothing left to append to.
      entry = txn.entry
      next false unless entry
      # Rules run on every sync, so a row that already has every line is
      # skipped without taking its row locks; an edit that removes a line in
      # between is picked up by the next run. An explicit reapply
      # (ignore_attribute_locks) must not miss it, so it always checks under
      # the lock.
      next false if !ignore_attribute_locks && (lines - entry.notes.to_s.lines.map(&:strip)).empty?

      # The new notes are built from the current ones, so read, compare and
      # save under a row lock: an edit committed in between (which may also
      # lock the notes) is then seen instead of being overwritten. The
      # transaction row is locked before the entry row, the order syncs and
      # edits take them in (see Entry#lock_with_entryable!).
      Entry.transaction do
        entry.lock_with_entryable!
        notes = entry.notes.to_s
        missing = lines - notes.lines.map(&:strip)

        if missing.empty?
          false
        else
          text = missing.join("\n")
          entry.enrich_attribute(
            :notes,
            notes.blank? ? text : "#{notes.rstrip}\n#{text}",
            source: "rule",
            ignore_locks: ignore_attribute_locks
          )
        end
      end
    rescue ActiveRecord::RecordNotFound
      # Deleted between loading the entry and locking it.
      false
    end
  end
end
