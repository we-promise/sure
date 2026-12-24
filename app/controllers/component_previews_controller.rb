class ComponentPreviewsController < ViewComponentsController
  BOOLEAN_PARAMETERS = %w[
    checked disabled dot_only full_width marker show_balance show_date show_dot
    show_notes show_overflow show_percent truncate wrap
  ].freeze
  NUMERIC_PARAMETERS = {
    "progress_ring_component" => %w[percent size stroke_width],
    "tooltip_component" => %w[offset cross_axis]
  }.freeze

  before_action :cast_preview_parameters, only: :previews

  private
    def cast_preview_parameters
      BOOLEAN_PARAMETERS.each do |key|
        params[key] = ActiveModel::Type::Boolean.new.cast(params[key]) if params.key?(key)
      end

      preview_name = params[:path].to_s.split("/").first
      NUMERIC_PARAMETERS.fetch(preview_name, []).each do |key|
        params[key] = Float(params[key]) if params.key?(key)
      end
    rescue ArgumentError, TypeError
      raise ActionController::BadRequest, "Invalid numeric preview parameter"
    end
end
