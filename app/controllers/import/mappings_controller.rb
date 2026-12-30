class Import::MappingsController < ApplicationController
  include ViewableImports
  include ImportGuestGuardable

  before_action :set_import
  before_action :require_import_editable!

  def update
    # Under the row lock publishing takes, so a change can't land after the
    # import was validated and queued.
    locked = @import.with_lock do
      next true if @import.publish_claimed?

      update_mapping
      false
    end
    return redirect_to(import_path(@import), alert: t("imports.publish_locked")) if locked

    redirect_back_or_to import_confirm_path(@import)
  end

  private
    def update_mapping
      @mapping = @import.mappings.find(params[:id])

      if @mapping.is_a?(Import::SecurityMapping)
        # Security selections arrive as a combobox id in :value with no
        # mappable_id. A blank submission is an explicit clear; otherwise
        # resolve it now so the confirm screen reflects the matched state
        # immediately, or says why it couldn't be matched.
        if mapping_params[:value].blank?
          @mapping.clear_selection!
        elsif !@mapping.select!(mapping_params[:value], exchange_operating_mic: mapping_params[:exchange_operating_mic])
          flash[:alert] = @mapping.errors.full_messages.to_sentence
        end
      else
        @mapping.update! \
          create_when_empty: create_when_empty,
          mappable: mappable,
          value: mapping_params[:value]
      end
    end

    def mapping_params
      params.require(:import_mapping).permit(:key, :mappable_id, :value, :exchange_operating_mic)
    end

    def set_import
      @import = viewable_imports.find(params[:import_id])
    end

    # The mapping row already declares what it maps to, so neither the target
    # class nor the mapping class comes from request params any more. Both used
    # to reach `constantize`, which resolves any constant in the application
    # and then had class methods and constants looked up on it (CWE-470).
    def mappable
      target_class = @mapping.mappable_class
      return nil unless target_class

      @mappable ||= target_class.find_by(id: mapping_params[:mappable_id], family: Current.family)
    end

    def create_when_empty
      mapping_params[:mappable_id] == Import::Mapping::CREATE_NEW_KEY
    end
end
