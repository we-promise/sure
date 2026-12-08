require "test_helper"

class Family::SyncerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  setup do
    @family = families(:dylan_family)
  end

  test "applies rules in one ordered run per family after sync" do
    syncer = Family::Syncer.new(@family)

    assert_enqueued_with(job: ApplyRulesJob, args: [ @family, { warm_reports: true } ]) do
      syncer.perform_post_sync
    end
    assert_no_enqueued_jobs(only: RuleJob)
  end

  private
    def syncable_item_associations
      Family.reflect_on_all_associations(:has_many).select do |association|
        association.name.to_s.end_with?("_items") &&
          association.klass.included_modules.include?(Syncable)
      rescue NameError
        false
      end
    end
end
