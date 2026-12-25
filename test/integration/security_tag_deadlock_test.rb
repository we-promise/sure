require "test_helper"
require "timeout"

# Saving a security's tags locks the tags and then writes the taggings.
# Replacing a tag writes the taggings and then deletes the tag. PostgreSQL ends
# one of the two when they meet. Each runs on its own connection with real
# commits, because the deadlock is between two transactions.
class SecurityTagDeadlockTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  setup do
    @holding = holdings(:one)
    @security = @holding.security
    @family = @holding.account.family
    @old_tag = @family.tags.create!(name: "Deadlock old")
    @new_tag = @family.tags.create!(name: "Deadlock new")
    @security.set_tags_for(@family, [ @old_tag.id ])
    @delete = Queue.new
    @threads = []
    sign_in users(:family_admin)
  end

  teardown do
    @delete << true
    @threads.each do |thread|
      blocking { thread.join(10) }
      thread.kill if thread.alive?
    end
    Tagging.where(tag_id: [ @old_tag.id, @new_tag.id ]).delete_all
    Tag.where(id: [ @old_tag.id, @new_tag.id ]).delete_all
  end

  test "a save that deadlocks with a tag being replaced is tried again" do
    moved = Queue.new
    delete = @delete
    tag = Tag.find(@old_tag.id)
    # Holds the replacement between moving the taggings and deleting the tag.
    tag.define_singleton_method(:destroy!) do
      moved << true
      delete.pop
      super()
    end
    replacement = in_thread { tag.replace_and_destroy!(Tag.find(@new_tag.id)) }
    blocking { Timeout.timeout(10) { moved.pop } }

    save = in_thread { save_tags([ @old_tag.id, @new_tag.id ], previous: [ @old_tag.id ]) }
    wait_until_lock_waiting(save)
    delete << true

    assert_equal 302, blocking { save.value }
    assert blocking { replacement.join(10) }
    assert_equal [ @new_tag ], @security.tags_for(@family).to_a
  end

  private
    def save_tags(ids, previous:)
      patch tags_holding_path(@holding), params: { security: { id: @security.id, tag_ids: ids, previous_tag_ids: previous } }
      response.status
    end

    def in_thread
      thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { yield }
      end
      thread.report_on_exception = false
      @threads << thread
      thread
    end

    # Each parallel worker has its own database, so a blocked backend on this
    # one belongs to this test.
    def wait_until_lock_waiting(thread)
      deadline = 10.seconds.from_now
      until lock_waiting?
        flunk "the save finished without waiting on a lock" unless thread.alive?
        flunk "the save never waited on a lock" if Time.current > deadline
        blocking { sleep 0.01 }
      end
    end

    def lock_waiting?
      ActiveRecord::Base.uncached do
        ActiveRecord::Base.connection.select_value(<<~SQL)
          SELECT EXISTS (
            SELECT 1 FROM pg_stat_activity
            WHERE datname = current_database() AND cardinality(pg_blocking_pids(pid)) > 0
          )
        SQL
      end
    end

    # The test thread holds the autoload interlock; let the others load
    # constants while this one only waits.
    def blocking(&)
      ActiveSupport::Dependencies.interlock.permit_concurrent_loads(&)
    end
end
