# The household's own wording of the AI prompts, for a family admin.
class Settings::Ai::PromptsController < Settings::Ai::BaseController
  def show
    @breadcrumbs = ai_breadcrumbs([ t("breadcrumbs.ai_features"), settings_ai_features_path ], [ t("breadcrumbs.ai_prompts"), nil ])
    @family ||= Current.family
    @dropped_overrides = @family.dropped_ai_prompt_overrides
  end

  def update
    Current.family.update!(prompt_params)
    Current.family.clear_dropped_ai_prompt_overrides

    redirect_to settings_ai_prompts_path, notice: t(".success")
  rescue ActiveRecord::RecordInvalid => e
    # Re-render rather than redirect so a rejected edit doesn't discard what the
    # admin typed into a multi-thousand-character textarea.
    flash.now[:alert] = error_message_for(e.record)
    @family = e.record
    show
    render :show, status: :unprocessable_entity
  end

  private
    def error_message_for(record)
      if record.errors.size > 1
        t(".multiple_errors", count: Family::AiPromptable::MAX_LENGTH.to_fs(:delimited))
      else
        record.errors.full_messages.first
      end
    end

    def prompt_params
      params.require(:family).permit(*Family::AiPromptable::FIELDS)
    end
end
