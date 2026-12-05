# Three steps that make the figure trustworthy: settings saved, a gold price,
# and every account classified. Hidden once all three are done.
class Zakat::SetupChecklistComponent < ApplicationComponent
  Step = Data.define(:key, :complete, :path, :frame)

  attr_reader :result, :profile

  def initialize(result:, profile:)
    @result = result
    @profile = profile
  end

  def render?
    steps.any? { |step| !step.complete }
  end

  def steps
    @steps ||= [
      Step.new(key: :profile, complete: profile&.persisted? || false, path: helpers.edit_zakat_profile_path, frame: nil),
      Step.new(key: :price, complete: result.nisab&.price_per_gram.present?, path: helpers.zakat_metal_prices_path, frame: nil),
      Step.new(key: :accounts, complete: unclassified.nil?, path: accounts_path, frame: (:modal if unclassified&.account_id))
    ]
  end

  def completed_count = steps.count(&:complete)

  private
    def unclassified
      @unclassified ||= result.warnings.find { |w| w.code.to_s.in?(%w[unclassified_asset unclassified_receivable]) }
    end

    def accounts_path
      return helpers.edit_zakat_account_setting_path(unclassified.account_id) if unclassified&.account_id

      helpers.accounts_path
    end
end
