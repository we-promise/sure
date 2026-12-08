namespace :ai do
  desc "Regenerate the routing and manifest table in docs/llm-guides/ai-pipeline.md from Ai::Routes"
  task routes_doc: :environment do
    path = Rails.root.join("docs/llm-guides/ai-pipeline.md")
    start_marker, end_marker = "<!-- ai:routes_doc -->", "<!-- /ai:routes_doc -->"
    guide = File.read(path)
    abort "#{path} has no #{start_marker} … #{end_marker} block" unless guide.include?(start_marker) && guide.include?(end_marker)

    table = "#{start_marker}\n#{Ai::Routes.doc_table}\n#{end_marker}"
    File.write(path, guide.sub(/#{Regexp.escape(start_marker)}.*?#{Regexp.escape(end_marker)}/m) { table })
    puts "Updated #{path.relative_path_from(Rails.root)}"
  end

  # The eval tasks run it first, so a run from the shell uses the configuration the workers load.
  desc "Load AI_CONFIG, else the deprecated AI environment variables and Self-Hosting settings, into the AI tables, as an AI worker does at boot"
  task load_config: :environment do
    Ai::ConfigFile.boot!
  end

  desc "Print the AI configuration as an AI config file (AI_CONFIG), keys as ${AI_KEY_<ENDPOINT>} placeholders. " \
       "With `-- --with-secrets`, also write their values to .env.ai_config_secrets"
  task export_config: :environment do
    yaml, secrets = Ai::ConfigExport.call
    puts yaml
    if ARGV.include?("--with-secrets")
      path = Ai::ConfigExport.write_secrets(secrets)
      warn "Wrote #{secrets.size} secret#{"s" unless secrets.size == 1} to #{path} (mode 600). Move it to your secret store."
    end
    # Rake would run the flags after `--` as tasks.
    exit
  end
end
