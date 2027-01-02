class Import::QifCategorySelectionsController < ApplicationController
  include ViewableImports
  include ImportGuestGuardable

  layout "imports"

  before_action :set_import
  before_action :require_import_editable!, only: :update
  around_action :lock_changeable_import, only: :update

  def show
    valid_formats         = @import.valid_date_formats_with_preview
    @date_formats         = valid_formats.map { |f| [ f[:label], f[:format] ] }
    @date_previews        = valid_formats.each_with_object({}) { |f, h| h[f[:format]] = f[:preview] }
    @categories           = @import.row_categories
    @tags                 = @import.row_tags
    @category_counts      = @import.rows.group(:category).count.reject { |k, _| k.blank? }
    @tag_counts           = compute_tag_counts
    @split_categories      = @import.split_categories
    @has_split_transactions = @import.has_split_transactions?
    @unknown_account_types  = @import.unknown_qif_account_types
    @skipped_future_entries_count = @import.skipped_future_entries_count
    @selection_list_changed = flash[:qif_selection_list_changed].present?
  end

  def update
    date_format_changed = selection_params[:date_format].present? && selection_params[:date_format] != @import.qif_date_format

    # If the user changed the date format, re-generate rows with the new format.
    if date_format_changed
      offered_lists = [ @import.row_categories, @import.row_tags ]

      # The rows are rebuilt from the file, so a selection saved for the old
      # rows no longer applies; it would also hide split categories and tags
      # that only appear with the new format.
      @import.column_mappings = @import.column_mappings.except("qif_selected_categories", "qif_selected_tags")
      @import.qif_date_format = selection_params[:date_format]
      @import.update_column(:column_mappings, @import.column_mappings)
      @import.generate_rows_from_csv

      # The form only listed what the rows held with the old format. If the
      # lists differ now, show them again so the user can choose from all
      # categories and tags before anything is cleared.
      if [ @import.row_categories, @import.row_tags ] != offered_lists
        flash[:qif_selection_list_changed] = true
        redirect_to import_qif_category_selection_path(@import) and return
      end
    end

    all_categories = @import.row_categories
    all_tags       = @import.row_tags

    selected_categories = Array(selection_params[:categories]).reject(&:blank?)
    selected_tags       = Array(selection_params[:tags]).reject(&:blank?)

    deselected_categories = all_categories - selected_categories
    deselected_tags       = all_tags - selected_tags

    ActiveRecord::Base.transaction do
      @import.column_mappings = (@import.column_mappings || {}).merge(
        "qif_selected_categories" => selected_categories,
        "qif_selected_tags" => selected_tags
      )
      @import.save!(validate: false)

      # Clear category on rows whose category was deselected
      if deselected_categories.any?
        @import.rows.where(category: deselected_categories).update_all(category: "")
      end

      # Strip deselected tags from any row that carries them
      if deselected_tags.any?
        @import.rows.where.not(tags: [ nil, "" ]).find_each do |row|
          remaining    = row.tags_list - deselected_tags
          remaining.reject!(&:blank?)
          updated_tags = remaining.join("|")
          row.update_column(:tags, updated_tags) if updated_tags != row.tags.to_s
        end
      end

      @import.sync_mappings
    end

    # A new date format can move entries past today. Say so before moving on.
    next_path = if date_format_changed && @import.skipped_future_entries_count.positive?
      import_qif_category_selection_path(@import)
    else
      import_clean_path(@import)
    end

    redirect_to next_path, notice: t(".success")
  end

  private

    def set_import
      @import = viewable_imports.find(params[:import_id])

      unless @import.is_a?(QifImport)
        redirect_to imports_path and return
      end
    end

    def compute_tag_counts
      counts = Hash.new(0)
      @import.rows.each do |row|
        row.tags_list.each { |tag| counts[tag] += 1 unless tag.blank? }
      end
      counts
    end

    def selection_params
      params.permit(:date_format, categories: [], tags: [])
    end
end
