require "test_helper"

class InstallationIdentityTest < ActiveSupport::TestCase
  test "identity is persisted without changing Rails metadata and survives time and secret changes" do
    metadata = ActiveRecord::Base.connection_pool.internal_metadata
    connection = ActiveRecord::Base.connection
    connection.execute("DELETE FROM #{connection.quote_table_name(metadata.table_name)} WHERE key = #{connection.quote(InstallationIdentity::METADATA_KEY)}")
    environment = metadata[:environment]
    schema_sha1 = metadata[:schema_sha1]
    first = InstallationIdentity.telemetry_id
    uuid = metadata[InstallationIdentity::METADATA_KEY]
    assert_match(/\A[0-9a-f-]{36}\z/, uuid)
    assert_match(/\A[0-9a-f]{64}\z/, first)
    assert_not_equal uuid, first
    Rails.application.key_generator.expects(:generate_key).never
    travel 3.days do
      assert_equal first, InstallationIdentity.telemetry_id
    end
    assert_equal uuid, metadata[InstallationIdentity::METADATA_KEY]
    assert_equal environment, metadata[:environment]
    assert_equal schema_sha1, metadata[:schema_sha1]
  end

  test "disabled metadata does not create an identity" do
    metadata = ActiveRecord::Base.connection_pool.internal_metadata
    ActiveRecord::Base.connection_pool.stubs(:internal_metadata).returns(metadata)
    metadata.stubs(:enabled?).returns(false)
    assert_nil InstallationIdentity.telemetry_id
  end
end
