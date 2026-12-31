require "test_helper"

class ImportJobTest < ActiveJob::TestCase
  test "import is published" do
    import = imports(:transaction)
    import.expects(:publish).with(publish_token: nil).once

    ImportJob.perform_now(import)
  end

  test "import is published with its claim token" do
    import = imports(:transaction)
    import.expects(:publish).with(publish_token: "publish-token").once

    ImportJob.perform_now(import, publish_token: "publish-token")
  end

  test "account names stay out of the log" do
    log = StringIO.new
    logger = ActiveJob::Base.logger
    ActiveJob::Base.logger = ActiveSupport::Logger.new(log)
    ImportJob.perform_later(imports(:transaction), matched_account_ids: { "Private Savings" => SecureRandom.uuid })

    assert_match "Enqueued ImportJob", log.string
    assert_no_match "Private Savings", log.string
  ensure
    ActiveJob::Base.logger = logger
  end
end
