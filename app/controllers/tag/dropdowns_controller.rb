class Tag::DropdownsController < ApplicationController
  def show
    @entry = Current.accessible_entries.where(entryable_type: "Transaction").find(params[:entry_id])
    @transaction = @entry.transaction
    @selected_tag_ids = @transaction.tag_ids.to_set
    # Applied tags first. A toggle re-renders only its own row, so the order
    # holds while the list is open; DS::Popover fetches it again on next open.
    @tags = Current.family.tags.alphabetically.partition { |tag| @selected_tag_ids.include?(tag.id) }.flatten
  end
end
