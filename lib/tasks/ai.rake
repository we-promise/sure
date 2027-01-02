namespace :ai do
  # Replaces the block between <!-- ai:NAME --> and <!-- /ai:NAME --> in the doc at `path` with `table`.
  def write_doc_table(path, name, table)
    path = Rails.root.join(path)
    start_marker, end_marker = "<!-- ai:#{name} -->", "<!-- /ai:#{name} -->"
    guide = File.read(path)
    abort "#{path} has no #{start_marker} … #{end_marker} block" unless guide.include?(start_marker) && guide.include?(end_marker)

    block = "#{start_marker}\n#{table}\n#{end_marker}"
    File.write(path, guide.sub(/#{Regexp.escape(start_marker)}.*?#{Regexp.escape(end_marker)}/m) { block })
    puts "Updated #{path.relative_path_from(Rails.root)}"
  end

  desc "Regenerate the routing and manifest table in docs/llm-guides/ai-pipeline.md from Ai::Routes"
  task routes_doc: :environment do
    write_doc_table("docs/llm-guides/ai-pipeline.md", "routes_doc", Ai::Routes.doc_table)
  end

  desc "Regenerate the presets table in docs/hosting/ai.md from config/ai/presets"
  task presets_doc: :environment do
    write_doc_table("docs/hosting/ai.md", "presets_doc", Ai::Preset.doc_table)
  end

  desc "Load AI_CONFIG, else the deprecated AI environment variables and Self-Hosting settings, into the AI tables, as an AI worker does at boot"
  task load_config: :environment do
    Ai::ConfigFile.boot!(strict: true)
  end

  # The eval tasks run it first. They use the configuration the AI workers installed, even one
  # with no endpoints: this container may lack their AI_CONFIG, and loading without it would
  # replace theirs. Only a database that never had one loaded (a fresh eval database) gets one,
  # as ai:load_config does. Checked under the loader's lock, so a worker's first load can't land
  # between the check and this load.
  task installed_config: :environment do
    Ai::ConfigLoader.with_lock { Setting.stored(:ai_config_digest) ? Ai::ModelRegistry.refresh! : Ai::ConfigFile.boot! }
  end

  desc "Print the AI configuration as an AI config file (AI_CONFIG), keys as ${AI_KEY_<ENDPOINT>} placeholders. " \
       "With `-- --with-secrets`, also write their values to .env.ai_config_secrets"
  task export_config: :environment do
    yaml, secrets = Ai::ConfigExport.call
    puts yaml
    flags = ARGV.drop_while { _1 != "--" }.drop(1)
    if flags.include?("--with-secrets")
      path = Ai::ConfigExport.write_secrets(secrets)
      warn "Wrote #{secrets.size} secret#{"s" unless secrets.size == 1} to #{path} (mode 600). Move it to your secret store."
    end
    # Rake would run the flags after `--` as tasks; without any, the tasks named after it still run.
    flags.each { |flag| task(flag.to_sym) { } }
  end
end
