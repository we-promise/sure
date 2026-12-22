# One entry in a feature's ordered model list. The entry's own settings apply to it alone:
# prompt (an app/prompts folder), json_mode (over the endpoint's), reasoning_effort and
# context_window (over the model's; only the deprecated ENV path sets it, to keep the old token
# guard off PDF import).
class AiRoute < ApplicationRecord
  belongs_to :ai_model

  validates :feature, inclusion: { in: Ai::Routes.features.map(&:to_s) }
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, uniqueness: { scope: :feature }
  validates :json_mode, inclusion: { in: Ai::Config::Endpoint::JSON_MODES.map(&:to_s) }, allow_nil: true
  validates :reasoning_effort, format: { with: /\A[a-z]+\z/ }, length: { maximum: 16 }, allow_nil: true
  validates :context_window, numericality: { only_integer: true, in: 1..Ai::Config::MAX_INTEGER }, allow_nil: true
  validate :one_embedding_model
  # Only on the settings pages: a config file or the old ENV may list a model the router then
  # skips, and a boot shouldn't fail over it.
  validate :model_meets_feature_needs, on: :page
  validate :prompt_exists
  validate :reasoning_needs_thinking

  after_commit { Ai::Config.expire }

  # Saves `feature`'s whole list, in order, for it and the features that share it
  # (Ai::Routes.saved_with), whose prompts are their own: a model they keep keeps its prompt (one a
  # config file set). Call it inside Ai::ConfigEdit.call.
  def self.replace_list!(feature, entries)
    [ feature, *Ai::Routes.saved_with(feature) ].map(&:to_s).each do |member|
      prompts = where(feature: member).where.not(prompt: nil).pluck(:ai_model_id, :prompt).to_h unless member == feature.to_s
      where(feature: member).delete_all
      entries.each_with_index do |entry, position|
        attributes = member == feature.to_s ? entry : { **entry.except(:prompt), prompt: prompts[entry[:ai_model_id]] }.compact
        new(feature: member, position:, **attributes).save!(context: :page)
      end
    end
  end

  # Chat's models and its agents are one list in the table and two on the page: `entries` replaces
  # one kind and leaves the other. Agents go last, since only a household that chose them uses them.
  def self.replace_chat_list!(entries, agents: false)
    kept = in_order("chat").select { _1.agent? != agents }.map(&:entry)
    replace_list!("chat", agents ? kept + entries : entries + kept)
  end

  def self.in_order(feature) = includes(ai_model: :ai_endpoint).where(feature: feature.to_s).order(:position).to_a

  def agent? = ai_model.ai_endpoint.agent?

  # What one entry of a saved list holds.
  def entry = attributes.symbolize_keys.slice(:ai_model_id, :prompt, :json_mode, :reasoning_effort, :context_window).compact

  def to_config(model)
    model = model.with(context_window:) if context_window
    Ai::Route.new(feature:, model:, prompt:, json_mode:, reasoning_effort:)
  end

  private
    def prompt_exists
      errors.add(:prompt, :missing_prompt) if prompt.present? && !Ai::Prompt.exists?(prompt)
    end

    # Vectors from two embedding models live in different spaces, so `embed` can't fail over.
    def one_embedding_model
      errors.add(:position, :one_embedding_model) if feature == "embed" && position.to_i.positive?
    end

    # A feature runs only on a model with what it needs (Ai::Routes); a categorize or PDF import
    # entry needs either set, and an agent serves chat only.
    def model_meets_feature_needs
      return if ai_model.nil? || !Ai::Routes::MATRIX.key?(feature&.to_sym) || ai_model.serves?(feature)
      return errors.add(:ai_model, :agent_chat_only) if ai_model.ai_endpoint.agent?

      needs = Ai::Routes.needs_for(feature)
      errors.add(:ai_model, :incapable, needs: Array(needs.is_a?(Hash) ? needs.values : needs).flatten.uniq.join(", "))
    end

    def reasoning_needs_thinking
      return if reasoning_effort.nil? || ai_model.nil? || ai_model.capable?(:thinking)

      errors.add(:reasoning_effort, :needs_thinking)
    end
end
