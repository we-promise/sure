# Writes an AI configuration (Ai::Config::Structure) into the ai_* tables, as one transaction:
# endpoints are matched by name and models by endpoint and name, so their ids survive a reload;
# what the structure no longer lists is deleted, and the routes are replaced. A structure that
# doesn't validate raises Ai::Config::Structure::Invalid and writes nothing.
#
# A load whose digest matches the last one writes nothing, and loads are serialized by an advisory
# lock, so AI workers booting together don't race.
module Ai::ConfigLoader
  LOCK_KEY = Zlib.crc32("ai_config_loader")

  module_function

  # Returns the configuration's digest, whether or not the tables already held it, so a worker can
  # say which one it loaded (Ai::Health::Worker).
  # With a block instead of a structure, the block builds it under the lock: a reload reading
  # saved settings then can't write them back over a later save's reload.
  def load!(structure = nil, source:)
    # A savepoint inside a caller's transaction (the data migration), so a structure the tables
    # refuse leaves nothing behind even when the caller carries on.
    digest = with_lock do
      canonical = Ai::Config::Structure.from_config(Ai::Config::Structure.to_config(block_given? ? yield : structure, source:))
      digest = Digest::SHA256.hexdigest(JSON.generate(canonical))
      next digest if Setting.stored(:ai_config_digest) == digest && Setting.stored(:ai_config_source) == source.to_s

      write_tables(canonical)
      Setting.ai_own_model_features = nil   # the lists just written say which features follow chat
      Setting.ai_config_source = source.to_s
      Setting.ai_config_digest = digest
      canonical["settings"].each { |field, value| Setting.public_send("#{field}=", value) }
      digest
    end
    # Even when nothing changed: a stamp Redis refused last time is published now.
    Ai::Config.expire
    digest
  rescue ActiveRecord::RecordInvalid => e
    raise Ai::Config::Structure::Invalid, "#{e.record.class.model_name.human} #{e.record.try(:name) || e.record.try(:feature)}: #{e.record.errors.full_messages.to_sentence}"
  end

  # Keeps the tables as they are and makes them the UI's: an AI worker with neither the config file
  # nor the old ENV, after one of them configured AI. Removing them and managing AI in the UI then
  # keeps what they set up.
  def adopt!
    with_lock { Setting.ai_config_source = "ui" unless Setting.stored(:ai_config_source).in?([ nil, "ui" ]) }
    Ai::Config.expire
  end

  # Runs the block in a transaction holding the loader's lock. The settings pages save under it
  # too (Ai::ConfigEdit), so a load can't interleave with a page's save.
  def with_lock
    ActiveRecord::Base.transaction(requires_new: true) do
      ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?)", LOCK_KEY ]))
      yield
    end
  end

  # Readers of the tables (Ai::Config.from_tables) hold the lock shared, until their transaction
  # ends: they wait for a load to commit, and a load waits for them. A process never conflicts
  # with a lock it holds itself.
  def with_shared_lock
    ActiveRecord::Base.transaction(requires_new: true) do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.execute(ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock_shared(?)", LOCK_KEY ]))
      end
      yield
    end
  end

  def write_tables(canonical)
    endpoints = canonical["endpoints"].to_h do |entry|
      record = AiEndpoint.find_or_initialize_by(name: entry["name"])
      record.update!(entry.except("name", "models"))
      [ record.name, [ record, entry["models"] ] ]
    end
    dropped = AiEndpoint.where.not(name: endpoints.keys)
    Ai::FamilyData.removing(endpoints: dropped, source: "Ai::ConfigLoader") { dropped.destroy_all }

    models = endpoints.values.flat_map do |endpoint, entries|
      kept = entries.map do |entry|
        record = endpoint.ai_models.find_or_initialize_by(name: entry["name"])
        record.update!(AiModel.attributes_from(entry.except("name")))
        record
      end
      gone = endpoint.ai_models.where.not(id: kept.map(&:id))
      Ai::FamilyData.removing(models: gone, source: "Ai::ConfigLoader") { gone.destroy_all }
      kept
    end
    lookup = models.index_by { "#{_1.ai_endpoint.name}/#{_1.name}" }

    AiRoute.delete_all
    canonical["routes"].each do |feature, entries|
      entries.each_with_index do |entry, position|
        AiRoute.create!(feature:, position:, ai_model: lookup.fetch(entry["model"]), **entry.except("model").symbolize_keys)
      end
    end
  end
end
