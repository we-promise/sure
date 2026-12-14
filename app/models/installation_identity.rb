# A database-backed identity independent of Redis, deployment secrets and releases.
class InstallationIdentity
  METADATA_KEY = "sure_installation_id".freeze

  def self.telemetry_id
    metadata = ActiveRecord::Base.connection_pool.internal_metadata
    return unless metadata.enabled?

    ActiveRecord::Base.connection_pool.with_connection do |connection|
      value = metadata[METADATA_KEY]
      unless value
        # []= is an update-or-create, so concurrent first use could overwrite
        # another process's UUID. The metadata primary key elects one winner.
        table = connection.quote_table_name(metadata.table_name)
        connection.execute(<<~SQL)
          INSERT INTO #{table} (key, value, created_at, updated_at)
          VALUES (#{connection.quote(METADATA_KEY)}, #{connection.quote(SecureRandom.uuid)}, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
          ON CONFLICT (key) DO NOTHING
        SQL
        value = metadata[METADATA_KEY]
      end
      return if value.blank?

      # Domain-separated pseudonym; no Rails secret or calendar date involved.
      Digest::SHA256.hexdigest("sure-installation-telemetry:v1:#{value}")
    end
  end
end
