# Writes an AI configuration (Ai::Config::Structure) into the ai_* tables, as one transaction:
# endpoints are matched by name and models by endpoint and name, so their ids survive a reload;
# what the structure no longer lists is deleted, and the routes are replaced. A structure that
# doesn't validate raises Ai::Config::Structure::Invalid and writes nothing.
#
# A load whose digest matches the last one is skipped, and loads are serialized by an advisory
# lock, so AI workers booting together don't race.
module Ai::ConfigLoader
  LOCK_KEY = Zlib.crc32("ai_config_loader")

  module_function

  # Returns true when it wrote the tables, false when they already held this configuration.
  def load!(structure, source:)
    config = Ai::Config::Structure.to_config(structure, source:)
    canonical = Ai::Config::Structure.from_config(config)
    digest = Digest::SHA256.hexdigest(JSON.generate(canonical))

    written = ActiveRecord::Base.transaction do
      ActiveRecord::Base.connection.select_value(ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?)", LOCK_KEY ]))
      next false if Setting.ai_config_digest == digest && Setting.ai_config_source == source.to_s

      write_tables(canonical)
      Setting.ai_config_source = source.to_s
      Setting.ai_config_digest = digest
      canonical["settings"].each { |field, value| Setting.public_send("#{field}=", value) }
      true
    end
    Ai::Config.expire if written
    written
  rescue ActiveRecord::RecordInvalid => e
    raise Ai::Config::Structure::Invalid, "#{e.record.class.model_name.human} #{e.record.try(:name) || e.record.try(:feature)}: #{e.record.errors.full_messages.to_sentence}"
  end

  def write_tables(canonical)
    endpoints = canonical["endpoints"].to_h do |entry|
      record = AiEndpoint.find_or_initialize_by(name: entry["name"])
      record.update!(entry.except("name", "models"))
      [ record.name, [ record, entry["models"] ] ]
    end
    AiEndpoint.where.not(name: endpoints.keys).destroy_all

    models = endpoints.values.flat_map do |endpoint, entries|
      kept = entries.map do |entry|
        record = endpoint.ai_models.find_or_initialize_by(name: entry["name"])
        prices = entry["prices"].to_h
        record.update!(entry.except("name", "prices").merge(AiModel::PRICES.to_h { |kind, column| [ column, prices[kind.to_s] ] }))
        record
      end
      endpoint.ai_models.where.not(id: kept.map(&:id)).destroy_all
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
