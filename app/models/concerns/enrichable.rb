# Enrichable models can have 1+ of their fields enriched by various
# external sources (i.e. Plaid) or internal sources (i.e. Rules)
#
# This module defines how models should, lock, unlock, and edit attributes
# based on the source of the edit.  User edits always take highest precedence.
#
# For example:
#
# If a Rule tells us to set the category to "Groceries", but the user later overrides
# a transaction with a category of "Food", we should not override the category again.
#
module Enrichable
  extend ActiveSupport::Concern

  InvalidAttributeError = Class.new(StandardError)

  included do
    has_many :data_enrichments, as: :enrichable, dependent: :destroy

    scope :enrichable, ->(attrs) {
      attrs = Array(attrs).map(&:to_s)
      json_condition = attrs.each_with_object({}) { |attr, hash| hash[attr] = true }
      where.not(Arel.sql("#{table_name}.locked_attributes ?| array[:keys]"), keys: attrs)
    }
  end

  class_methods do
    # Override in models to define family-scoped query
    def family_scope(family)
      none
    end

    # Clears AI-sourced enrichments for every record of this type in the family.
    # Returns the number of cache entries actually removed, not the number of
    # records visited, so callers can report a figure that means something.
    #
    # A single bad record would otherwise abort the sweep and throw away the
    # tally of everything already cleared, so callers may pass a block to handle
    # per-record failures and keep going.
    def clear_ai_cache(family, &on_record_error)
      count = 0
      family_scope(family).find_each do |record|
        count += record.clear_ai_cache
      rescue => e
        raise unless on_record_error

        on_record_error.call(record, e)
      end
      count
    end
  end

  # Convenience method for a single attribute
  def enrich_attribute(attr, value, source:, metadata: {}, ignore_locks: false)
    enrich_attributes({ attr => value }, source:, metadata:, ignore_locks:)
  end

  # Enriches and logs all attributes that:
  # - Are not locked (unless ignore_locks: true, e.g. an explicit rule re-apply)
  # - Are not ignored
  # - Have changed value from the last saved value
  # Returns true if any attributes were actually changed, false otherwise
  def enrich_attributes(attrs, source:, metadata: {}, ignore_locks: false)
    # Track current values before modification for virtual attributes (like tag_ids)
    current_values = {}
    enrichable_attrs = Array(attrs).reject do |attr_key, attr_value|
      if (locked?(attr_key) && !ignore_locks) || ignored_enrichable_attributes.include?(attr_key)
        true
      else
        # For virtual attributes (like tag_ids), use the getter method
        # For regular attributes, use self[attr_key]
        current_value = if respond_to?(attr_key.to_sym)
          send(attr_key.to_sym)
        else
          self[attr_key.to_s]
        end

        if current_value.is_a?(Array) && attr_value.is_a?(Array)
          current_values[attr_key] = current_value
          same_enrichable_array?(attr_key, current_value, attr_value)
        else
          current_values[attr_key] = current_value
          current_value == attr_value
        end
      end
    end

    return false if enrichable_attrs.empty?

    # A new record's first save isn't technically an "enrichment", so it is
    # not logged. Captured before saving, which clears new_record?.
    was_new = new_record?

    was_modified = false
    saved = false
    # requires_new: callers such as Account::ProviderImportAdapter already hold
    # a transaction, and without a savepoint the Rollback below would be
    # swallowed by the outer block and undo nothing.
    ActiveRecord::Base.transaction(requires_new: true) do
      # The locks checked above may be stale: a user edit can commit its value
      # and lock after this record was loaded. Re-read the locks under a row
      # lock, which also waits for an edit still in progress
      # (see #save_and_lock_attributes), so a sync never overwrites it.
      unless ignore_locks || new_record?
        reload_locked_attributes_for_update
        enrichable_attrs = enrichable_attrs.reject { |attr_key, _| locked?(attr_key) }
        next if enrichable_attrs.empty?
      end

      enrichable_attrs.each do |attr, value|
        self.send("#{attr}=", value)
      end

      # A refused save leaves nothing behind: no provenance rows, and no join
      # rows a virtual setter (tag_ids=) wrote before save ran. The block
      # swallows Rollback, so the method returns false and errors stay set.
      raise ActiveRecord::Rollback unless save
      saved = true

      # Provenance is logged only once the save is known to have succeeded.
      unless was_new
        enrichable_attrs.each do |attr, value|
          log_enrichment(attribute_name: attr, attribute_value: value, source: source, metadata: metadata)
        end
      end

      # For virtual attributes (like tag_ids), previous_changes won't track them
      # So we need to check if the value actually changed by comparing before/after
      if previous_changes.any?
        was_modified = true
      else
        # Check if any virtual attributes changed by comparing current value with what we set
        enrichable_attrs.each do |attr, new_value|
          # Get the current value after save (for virtual attributes, this reflects the change)
          current_value = if respond_to?(attr.to_sym)
            send(attr.to_sym)
          else
            self[attr.to_s]
          end

          old_value = current_values[attr]
          if old_value.is_a?(Array) && new_value.is_a?(Array) && current_value.is_a?(Array)
            was_modified = true unless same_enrichable_array?(attr, old_value, current_value)
          elsif old_value != current_value
            was_modified = true
          end
          break if was_modified
        end
      end
    end

    reset_collection_caches(enrichable_attrs.map(&:first)) unless saved

    # Return whether any attributes were actually saved
    was_modified
  end

  # Runs each step through enrich_attributes, in order and in one savepoint,
  # for writers that must survive the record refusing a value. A step is a
  # hash of attributes, or a callable returning one that is evaluated after
  # the earlier steps have saved; blank steps are skipped.
  #
  # Returns nil when every step landed or changed nothing, or the refused
  # save's error messages. `false` from enrich_attributes is not a refusal on
  # its own: it is also the answer when every attribute was locked or
  # unchanged, so only populated errors tell the two apart.
  #
  # On a refusal nothing persists, and the record is left as it was loaded:
  # the rejected values are unassigned and the errors cleared. Left in place,
  # they would get the next write in the same sync refused for the wrong
  # attribute, and a later no-op write would report a refusal that did not
  # happen. Callers log the returned messages themselves.
  def enrich_attributes_unless_refused(*steps, source:, metadata: {})
    refusal = nil
    attempted = []

    ActiveRecord::Base.transaction(requires_new: true) do
      steps.each do |step|
        attrs = step.respond_to?(:call) ? step.call : step
        next if attrs.blank?

        attempted << attrs
        enrich_attributes(attrs, source:, metadata:)
        next if errors.empty?

        refusal = errors.full_messages
        raise ActiveRecord::Rollback
      end
    end
    return nil if refusal.nil?

    # An earlier step's rolled-back save leaves its values applied in memory,
    # which only a reload undoes.
    if attempted.one?
      restore_attributes(attempted.first.keys.map(&:to_s))
    else
      reload
    end
    errors.clear

    refusal
  end

  def locked?(attr)
    locked_attributes[attr.to_s].present?
  end

  def enrichable?(attr)
    !locked?(attr)
  end

  # Merges into the locks as committed now, not as loaded with the record, so
  # a lock another writer saved meanwhile is kept.
  def lock_attr!(attr)
    write_locked_attributes { |locks| locks.merge(attr.to_s => Time.current) }
  end

  def unlock_attr!(attr)
    write_locked_attributes { |locks| locks.except(attr.to_s) }
  end

  # Locks every attribute the last save changed, in one write.
  def lock_saved_attributes!
    attrs = saved_changes.keys.reject { |attr| ignored_enrichable_attributes.include?(attr) }
    return if attrs.empty?

    locked_at = Time.current
    write_locked_attributes { |locks| locks.merge(attrs.index_with { locked_at }) }
  end

  # Saves a user's edit and locks the attributes it changed in one database
  # transaction. Syncs re-read locks under a row lock before they write (see
  # #enrich_attributes), so they see the edit together with its locks or wait
  # for both; saving and locking in two commits let a sync overwrite the edit
  # in between.
  #
  # The block saves the record and returns whether it did. When it returns
  # false the transaction (a savepoint inside an outer one) rolls back, so
  # nothing the block wrote is kept.
  #
  # @param after_lock [Proc, nil] runs after the locks are saved, in the same
  #   transaction, for writes that would replace the saved changes they read
  # @yieldreturn [Boolean] whether the save succeeded
  # @return [Boolean] the block's result
  def save_and_lock_attributes(after_lock: nil)
    saved = false
    self.class.transaction(requires_new: true) do
      reload_locked_attributes_for_update if persisted?
      raise ActiveRecord::Rollback unless yield

      remember_created_row_locks
      lock_saved_attributes!
      after_lock&.call
      saved = true
    end
    saved
  end

  # Returns the number of AI cache entries removed from this record.
  def clear_ai_cache
    removed_count = 0

    ActiveRecord::Base.transaction do
      # The record first, then its enrichments, in the order a save followed by
      # log_enrichment (or a category change ending a claim) locks them, so the
      # two cannot deadlock. It also reads the values as they stand under lock.
      # A record deleted since it was loaded took its enrichments with it.
      begin
        lock!
      rescue ActiveRecord::RecordNotFound
        return 0
      end

      ai_enrichments = data_enrichments.where(source: "ai")

      # Only unlock attributes where current value still matches what AI set
      # If user changed the value, they took ownership - don't unlock, even
      # once they change it back (the change marked the record superseded)
      attrs_to_unlock = ai_enrichments.select do |enrichment|
        attr_name = enrichment.attribute_name
        current_value = respond_to?(attr_name) ? send(attr_name) : self[attr_name]
        set = current_value.is_a?(Array) && enrichment.value.is_a?(Array) && enrichable_set(attr_name, current_value)
        same_value = set ? set == enrichable_set(attr_name, enrichment.value) : current_value.to_s == enrichment.value.to_s
        same_value && enrichment.metadata&.dig("superseded") != true
      end.map(&:attribute_name).uniq

      # Batch unlock in a single update
      if attrs_to_unlock.any?
        new_locked_attrs = locked_attributes.except(*attrs_to_unlock)
        update_column(:locked_attributes, new_locked_attrs) if new_locked_attrs != locked_attributes
      end

      # Delete AI enrichment records
      removed_count = ai_enrichments.delete_all

      # Views and totals filtered on provenance use Family#entries_cache_version.
      # delete_all changes neither entries nor categories, so touch the record
      # like a normal save would; `has_one :entry, touch: true` carries it to
      # the entry. This stays inside the transaction so the cache invalidation
      # commits or rolls back with the deletion.
      touch if removed_count.positive?
    end

    removed_count
  end

  # Loads the committed locks with a row lock held until the surrounding
  # transaction ends, so lock_attr! merges into current locks rather than the
  # ones loaded with the record. An unsaved change to the locks is kept.
  # Skipped while a row lock this record took is still held: nothing else can
  # have written the locks since.
  #
  # @return [void]
  def reload_locked_attributes_for_update
    return if row_locked?

    # unscoped: called inside a class method on a relation (Entry.bulk_update!),
    # where the class's own queries would otherwise inherit that relation.
    fresh = self.class.uncached { self.class.unscoped.where(id: id).lock.pick(:locked_attributes) }
    remember_row_lock
    return if locked_attributes_changed?

    self.locked_attributes = fresh || {}
    clear_attribute_changes([ :locked_attributes ])
  end

  # Records that this record's row was just locked with its current values,
  # for #row_locked?.
  #
  # @return [void]
  def remember_row_lock
    @row_lock_transaction = self.class.current_transaction
  end

  # A row this transaction just inserted is invisible to everyone else until
  # it commits, so it counts as locked.
  #
  # @return [void]
  def remember_created_row_locks
    remember_row_lock if previously_new_record?
  end

  private
    # Whether the database transaction that locked this record's row is still
    # open. Rolling back to a savepoint releases the locks taken after it, and
    # that transaction then no longer reports open.
    def row_locked?
      persisted? && @row_lock_transaction&.open? || false
    end

    def write_locked_attributes
      return update!(locked_attributes: yield(locked_attributes)) if new_record? || row_locked?

      self.class.transaction(requires_new: true) do
        reload_locked_attributes_for_update
        update!(locked_attributes: yield(locked_attributes))
      end
    end

    # The rollback removes the join rows a collection setter such as tag_ids=
    # inserted, but not the records it loaded into the association. Resetting
    # makes the next read go to the database, so the instance stops reporting
    # the refused ids as current. Errors and plain attributes are untouched.
    def reset_collection_caches(attr_names)
      attr_names.each do |attr_name|
        reflection = self.class.reflect_on_all_associations.find do |r|
          r.collection? && "#{r.name.to_s.singularize}_ids" == attr_name.to_s
        end
        next unless reflection

        association(reflection.name).reset
        association(reflection.through_reflection.name).reset if reflection.through_reflection?
      end
    end

    def log_enrichment(attribute_name:, attribute_value:, source:, metadata: {})
      de = DataEnrichment.find_or_create_by(
        enrichable: self,
        attribute_name: attribute_name,
        source: source,
      )

      de.value = attribute_value
      de.metadata = metadata
      de.save
    end

    def ignored_enrichable_attributes
      %w[id updated_at created_at]
    end

    # Whether two values of an array attribute hold the same: as sets where
    # the model stores the attribute as one (enrichable_set), otherwise in any
    # order.
    def same_enrichable_array?(attr, a, b)
      set = enrichable_set(attr, a)
      set ? set == enrichable_set(attr, b) : a.sort == b.sort
    end

    # A model whose setter stores an array attribute as a set (tag_ids=)
    # overrides this to return the values as that set, comparable with ==;
    # nil means the attribute is not one.
    def enrichable_set(_attr, _values)
      nil
    end
end
