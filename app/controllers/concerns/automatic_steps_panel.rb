# Redraws the Categories or Merchants page's panel after one of its switches is saved.
module AutomaticStepsPanel
  private
    def respond_with_panel(feature, **messages)
      respond_to do |format|
        format.html { redirect_to (feature == :categorize ? categories_path : family_merchants_path), messages }
        format.turbo_stream do
          messages.each { |type, message| flash.now[type] = message }
          render turbo_stream: [ turbo_stream.replace("automatic_#{feature}", partial: "rules/automatic_steps", locals: { feature: }),
                                 *Array(flash_notification_stream_items) ]
        end
      end
    end
end
