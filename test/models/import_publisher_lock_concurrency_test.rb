require "test_helper"

# Separate connections need committed records, so this family isn't a fixture.
class ImportPublisherLockConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Import race", currency: "USD", default_account_sharing: "shared")
    @users = 2.times.map do |index|
      User.create!(family: @family, first_name: "Member #{index}", role: "admin",
        email: "import-race-#{SecureRandom.hex(6)}@example.com", password: "Race-password-1!")
    end
    @imports = @users.map.with_index do |user, index|
      import = QifImport.create!(family: @family)
      import.update!(raw_file_str: "!Account\nNRace account #{index}\nTBank\n^\n!Type:Bank\nD01/02/2024\nT-10.00\nPTest\n^\n")
      import.generate_rows_from_csv
      QifImport.find(import.id).tap { |loaded| loaded.publisher_id = user.id }
    end
  end

  teardown do
    @imports&.each { |import| Import.find(import.id).destroy! }
    @users&.each { |user| User.where(id: user.id).destroy_all }
    Family.where(id: @family.id).destroy_all if @family
  end

  test "two members can create accounts that are shared with each other at the same time" do
    # Both jobs hold the lock on their own publisher before either one adds
    # the share for the other.
    barrier = Concurrent::CyclicBarrier.new(2)
    @imports.each do |import|
      import.family.define_singleton_method(:share_all_by_default?) { barrier.wait(10) || true }
    end

    @imports.map { |import| Thread.new { ActiveRecord::Base.connection_pool.with_connection { import.publish } } }.each { |thread| thread.join(30) }

    @imports.zip(@users) do |import, user|
      assert_equal "complete", import.reload.status, import.error
      account = import.accounts.sole
      assert_equal user, account.owner
      assert_equal (@users - [ user ]).map(&:id), account.account_shares.pluck(:user_id)
    end
    assert_not barrier.broken?
  end
end
