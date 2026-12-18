namespace :evals do
  desc "List all evaluation datasets"
  task list_datasets: :environment do
    datasets = Eval::Dataset.order(:eval_type, :name)

    if datasets.empty?
      puts "No datasets found. Import a dataset with: rake evals:import_dataset[path/to/file.yml]"
      next
    end

    puts "=" * 80
    puts "Available Evaluation Datasets"
    puts "=" * 80
    puts

    datasets.group_by(&:eval_type).each do |eval_type, type_datasets|
      puts "#{eval_type.titleize}:"
      puts "-" * 40

      type_datasets.each do |dataset|
        status = dataset.active ? "active" : "inactive"
        puts "  #{dataset.name} (v#{dataset.version}) - #{dataset.sample_count} samples [#{status}]"
        puts "    #{dataset.description}" if dataset.description.present?
      end
      puts
    end
  end

  desc "Import dataset from YAML file"
  task :import_dataset, [ :file_path ] => :environment do |_t, args|
    file_path = args[:file_path] || ENV["FILE"]

    if file_path.blank?
      puts "Usage: rake evals:import_dataset[path/to/file.yml]"
      puts "   or: FILE=path/to/file.yml rake evals:import_dataset"
      exit 1
    end

    unless File.exist?(file_path)
      puts "Error: File not found: #{file_path}"
      exit 1
    end

    puts "Importing dataset from #{file_path}..."

    dataset = Eval::Dataset.import_from_yaml(file_path)

    puts "Successfully imported dataset:"
    puts "  Name: #{dataset.name}"
    puts "  Type: #{dataset.eval_type}"
    puts "  Version: #{dataset.version}"
    puts "  Samples: #{dataset.sample_count}"

    stats = dataset.statistics
    puts "  By difficulty: #{stats[:by_difficulty].map { |k, v| "#{k}=#{v}" }.join(', ')}"
  end

  desc "Run evaluation against a model"
  task :run, [ :dataset_name, :model ] => %i[environment ai:installed_config] do |_t, args|
    exit_on_bad_eval_prompt
    dataset_name = args[:dataset_name] || ENV["DATASET"]
    model = args[:model] || ENV["MODEL"] || "gpt-4.1"
    provider = ENV["PROVIDER"] || "openai"

    if dataset_name.blank?
      puts "Usage: rake evals:run[dataset_name,model]"
      puts "   or: DATASET=name MODEL=gpt-4 rake evals:run"
      exit 1
    end

    dataset = Eval::Dataset.find_by(name: dataset_name)

    if dataset.nil?
      puts "Error: Dataset '#{dataset_name}' not found"
      puts "Available datasets:"
      Eval::Dataset.pluck(:name).each { |n| puts "  - #{n}" }
      exit 1
    end

    run_name = "#{dataset_name}_#{model}_#{Time.current.strftime('%Y%m%d_%H%M%S')}"

    puts "=" * 80
    puts "Starting Evaluation Run"
    puts "=" * 80
    puts "  Dataset: #{dataset.name} (#{dataset.sample_count} samples)"
    puts "  Type: #{dataset.eval_type}"
    puts "  Model: #{model}"
    puts "  Provider: #{provider}"
    puts "  Run Name: #{run_name}"
    puts

    eval_run = Eval::Run.prepare!(
      dataset: dataset,
      provider: provider,
      model: model,
      name: run_name,
      provider_config: split_config
    )

    runner = runner_class_for(dataset, provider).new(eval_run)

    puts "Running evaluation..."
    start_time = Time.current

    begin
      result = Ai::Capsule.outside { runner.run }
      duration = (Time.current - start_time).round(1)

      puts
      puts "=" * 80
      puts "Evaluation Complete"
      puts "=" * 80
      puts "  Status: #{result.status}"
      puts "  Duration: #{duration}s"
      puts "  Run ID: #{result.id}"
      puts
      puts "Metrics:"
      result.metrics.each do |key, value|
        next if value.is_a?(Hash) # Skip nested metrics for summary
        puts "  #{key}: #{format_metric_value(value)}"
      end

      # Show difficulty breakdown if available
      if result.metrics["by_difficulty"].present?
        puts
        puts "By Difficulty:"
        result.metrics["by_difficulty"].each do |difficulty, stats|
          puts "  #{difficulty}: #{stats['accuracy']}% accuracy (#{stats['correct']}/#{stats['count']})"
        end
      end

      exit_on_outage(result)
    rescue => e
      puts
      puts "Evaluation FAILED: #{e.message}"
      puts e.backtrace.first(5).join("\n") if ENV["DEBUG"]
      exit 1
    end
  end

  desc "Compare multiple models on a dataset"
  task :compare, [ :dataset_name ] => %i[environment ai:installed_config] do |_t, args|
    exit_on_bad_eval_prompt
    dataset_name = args[:dataset_name] || ENV["DATASET"]
    models = (ENV["MODELS"] || "gpt-4.1,gpt-4o-mini").split(",").map(&:strip)
    provider = ENV["PROVIDER"] || "openai"

    if dataset_name.blank?
      puts "Usage: MODELS=model1,model2 rake evals:compare[dataset_name]"
      exit 1
    end

    dataset = Eval::Dataset.find_by!(name: dataset_name)

    puts "=" * 80
    puts "Model Comparison"
    puts "=" * 80
    puts "  Dataset: #{dataset.name}"
    puts "  Models: #{models.join(', ')}"
    puts

    reference_date = Eval::Run.reference_date   # one for every model, even past midnight
    runs = models.map do |model|
      puts "Running evaluation for #{model}..."

      eval_run = Eval::Run.prepare!(
        dataset: dataset,
        provider: provider,
        model: model,
        name: "compare_#{model}_#{Time.current.to_i}",
        reference_date:
      )

      runner = dataset.runner_class.new(eval_run)
      Ai::Capsule.outside { runner.run }
    end

    puts
    puts "=" * 80
    puts "Comparison Results"
    puts "=" * 80
    puts

    reporter = Eval::Reporters::ComparisonReporter.new(runs)
    puts reporter.to_table

    summary = reporter.summary
    if summary.present?
      puts
      puts "Recommendations:"
      puts "  Best Accuracy: #{summary[:best_accuracy][:model]} (#{summary[:best_accuracy][:value]}%)"
      puts "  Lowest Cost: #{summary[:lowest_cost][:model]} ($#{summary[:lowest_cost][:value]})"
      puts "  Fastest: #{summary[:fastest][:model]} (#{summary[:fastest][:value]}ms)"
      puts
      puts "  #{summary[:recommendation]}"
    end

    # Export to CSV if requested
    if ENV["CSV"].present?
      csv_path = reporter.to_csv(ENV["CSV"])
      puts
      puts "Exported to: #{csv_path}"
    end
  end

  desc "Check assistant answers in a transcript file against their tool results (calls no model)"
  task :check_answers, [ :file_path ] => :environment do |_t, args|
    file_path = args[:file_path] || ENV["FILE"]
    abort("Usage: rake evals:check_answers[path/to/transcripts.yml]") if file_path.blank?
    abort("Error: File not found: #{file_path}") unless File.exist?(file_path)

    graded = Eval::AnswerCheck.grade_file(file_path)
    graded.reject { |answer| answer.check.faithful? }.each do |answer|
      puts "#{answer.id}: #{answer.answer["text"].squish.truncate(100)}"
      answer.check.problems.each { |problem| puts "  #{problem.code}: #{problem.detail}" }
    end

    puts "#{graded.size} answers, #{graded.count { |answer| !answer.check.faithful? }} with a problem"
    labelled = graded.select(&:labelled?)
    if labelled.any?
      puts "Against #{labelled.size} labels: #{labelled.count(&:false_pass?)} wrong answers passed, " \
           "#{labelled.count(&:false_fail?)} right answers failed"
    end
  end

  desc "Generate report for specific runs"
  task :report, [ :run_ids ] => :environment do |_t, args|
    run_ids = run_ids_from(args[:run_ids], args.extras, "RUN_IDS")

    runs = if run_ids.present?
      runs_for!(run_ids)
    else
      Eval::Run.completed.order(created_at: :desc).limit(5)
    end

    if runs.empty?
      puts "No runs found."
      exit 1
    end

    reporter = Eval::Reporters::ComparisonReporter.new(runs)

    puts reporter.to_table

    summary = reporter.summary
    if summary.present?
      puts
      puts "Summary:"
      puts "  Best Accuracy: #{summary[:best_accuracy][:model]} (#{summary[:best_accuracy][:value]}%)"
      puts "  Lowest Cost: #{summary[:lowest_cost][:model]} ($#{summary[:lowest_cost][:value]})"
      puts "  Fastest: #{summary[:fastest][:model]} (#{summary[:fastest][:value]}ms)"
    end

    if ENV["CSV"].present?
      csv_path = reporter.to_csv(ENV["CSV"])
      puts
      puts "Exported to: #{csv_path}"
    end
  end

  desc "Report the Bayes -> provider cascade (provider accuracy on the residual Bayes declines)"
  task :cascade, [ :bayes_run_id, :provider_run_ids ] => :environment do |_t, args|
    bayes_id = args[:bayes_run_id] || ENV["BAYES"]
    provider_ids = run_ids_from(args[:provider_run_ids], args.extras, "PROVIDERS")

    if bayes_id.blank? || provider_ids.blank?
      puts "Usage: rake evals:cascade[bayes_run_id,provider_run_id1,provider_run_id2]"
      puts "   or: BAYES=<run_id> PROVIDERS=<id1>,<id2> rake evals:cascade"
      puts
      puts "Produce the runs first, all on the same split:"
      puts "  PROVIDER=bayes SPLIT_ROLE=test rake 'evals:run[categorization_golden_v2,naive-bayes]'"
      puts "  PROVIDER=jev SPLIT_ROLE=test rake 'evals:run[categorization_golden_v2,jev-latest]'"
      exit 1
    end

    bayes_run = runs_for!([ bayes_id ]).first
    provider_runs = runs_for!(provider_ids)

    puts Eval::Reporters::CascadeReport.new(bayes_run: bayes_run, provider_runs: provider_runs)
  end

  desc "Analyze a candidate run against a baseline (calibration, disagreement, verdict)"
  task :analyze, [ :baseline_run_id, :candidate_run_id ] => :environment do |_t, args|
    baseline_id = args[:baseline_run_id] || ENV["BASELINE"]
    candidate_id = args[:candidate_run_id] || ENV["CANDIDATE"]

    if baseline_id.blank? || candidate_id.blank?
      puts "Usage: rake evals:analyze[baseline_run_id,candidate_run_id]"
      puts "   or: BASELINE=<run_id> CANDIDATE=<run_id> rake evals:analyze"
      puts
      puts "The candidate is the provider under evaluation; the baseline is what"
      puts "it would replace. Both runs must cover the same dataset."
      exit 1
    end

    baseline = Eval::Run.find(baseline_id)
    candidate = Eval::Run.find(candidate_id)

    puts "=" * 80
    puts "Candidate Analysis"
    puts "=" * 80
    puts "  Dataset:   #{candidate.dataset.name}"
    puts "  Baseline:  #{baseline.provider}:#{baseline.model}"
    puts "  Candidate: #{candidate.provider}:#{candidate.model}"
    puts

    puts Eval::Reporters::ComparisonReporter.new([ baseline, candidate ]).to_table
    puts

    puts "-" * 80
    puts "Confidence calibration -- #{candidate.provider}:#{candidate.model}"
    puts "-" * 80
    puts Eval::Metrics::Calibration.new(candidate).to_table
    puts

    disagreement = Eval::Reporters::DisagreementReport.new(baseline, candidate)
    puts "-" * 80
    puts "Disagreement"
    puts "-" * 80
    puts disagreement.to_table
    puts

    puts "-" * 80
    puts Eval::Reporters::Recommendation.new(
      baseline: baseline,
      candidate: candidate,
      disagreement: disagreement
    ).to_table
    puts
  end

  desc "Quick smoke test to verify the categorize route works"
  task smoke_test: %i[environment ai:installed_config] do
    exit_on_bad_eval_prompt
    puts "Running smoke test..."

    route = Ai::Config.current.routes_for(:categorize).first   # Jev too: the generation answers through its judgement
    unless route
      puts "FAIL: no model is configured for categorization"
      puts "Add an endpoint and a categorize route on Settings → Instance AI, or load an AI config file (AI_CONFIG, then bin/rails ai:load_config)"
      exit 1
    end

    puts "  Endpoint: #{route.endpoint.name}"
    puts "  Model: #{route.model.name}"

    # One categorization sample through the production generation and prompt.
    generation = Ai::Generations::CategorizeTransactions.new(
      transactions: [ { id: "test", amount: 10, classification: "expense", description: "McDonalds" } ],
      categories: [ { id: "1", name: "Food & Drink", is_subcategory: false, parent_id: nil } ],
      family: nil
    )
    result = Ai::Capsule.outside { generation.call(plan: Ai::Plan.new(feature: :categorize, lane: :background, routes: [ route ])) }

    # A success can still hold no answer for the sample (skipped as too long for the model); an
    # explicit null category is an answer.
    answer = result.value[:categorizations].find { _1[:transaction_id] == "test" } if result.success?
    if answer
      puts "  Test result: #{answer[:category_name] || 'null'}"
      puts
      puts "PASS: Provider is working correctly"
    else
      puts "FAIL: #{result.error&.message || result.availability&.reason || 'the model gave no answer for the sample'}"
      exit 1
    end
  end

  # EVAL_RECORDED=1: replay the model's answers from test/vcr_cassettes/ai/evals/ instead of
  # calling it (the free gate on every AI change: parsing, coercion and mapping, not prompt
  # quality, since a changed prompt was never shown to the model). With RECORD_CASSETTES=1 too,
  # record them. The cassette's name carries the dataset's recording digest and the runner's
  # batching, so editing a sample's input or context, or a setting that splits the requests
  # differently (LLM_CONTEXT_WINDOW), leaves no cassette rather than replaying the wrong answers.
  # A missing cassette skips the check, saying so; with EVAL_REQUIRE_RECORDING=1 (CI) it fails.
  def with_recorded_responses(dataset_name, model, batching: nil, &block)
    return block.call unless ENV["EVAL_RECORDED"] == "1"

    require "vcr"
    require "webmock"
    digest = Eval::Dataset.find_by!(name: dataset_name).recording_digest
    name = [ "ai/evals/#{dataset_name}", model.parameterize, digest, batching ].compact.join("_")
    recording = ENV["RECORD_CASSETTES"] == "1"
    path = Rails.root.join("test/vcr_cassettes/#{name}.yml")
    unless recording || path.exist?
      message = "No recorded responses at #{path.relative_path_from(Rails.root)}. Record them with RECORD_CASSETTES=1; " \
                "if an older cassette for it is there, the dataset's inputs or the batching settings changed, " \
                "or the dataset was imported before its sample ids were stable and needs importing again."
      abort(message) if ENV["EVAL_REQUIRE_RECORDING"] == "1"

      puts "#{message} Skipping."
      return nil
    end

    WebMock.enable!
    VCR.configure do |config|
      config.cassette_library_dir = Rails.root.join("test/vcr_cassettes").to_s
      config.hook_into :webmock
      %w[OPENAI_ACCESS_TOKEN ANTHROPIC_API_KEY].each { |key| config.filter_sensitive_data("<#{key}>") { ENV[key].presence } }
      # Keys saved in Settings reach the requests through the installed endpoints, not ENV.
      session_headers = []
      Ai::Config.current.endpoints.each do |endpoint|
        config.filter_sensitive_data("<#{endpoint.name.upcase}_API_KEY>") { endpoint.api_key.presence }
        endpoint.headers.each_key do |header|
          # A {session_id} value is filled with the id of a job or call when the request is sent, so the
          # template never appears in it: that header is redacted by name when the interaction is recorded.
          if endpoint.headers[header].to_s.include?("{session_id}")
            session_headers << header.to_s.downcase
            next
          end

          config.filter_sensitive_data("<#{endpoint.name.upcase}_#{header.to_s.upcase.tr("-", "_")}>") { endpoint.headers[header].presence }
        end
      end
      config.filter_sensitive_data("<JEV_API_KEY>") { Ai::LegacyEnvConfig::Jev.api_key } # pipelock:ignore
      # A gateway's session or routing cookie isn't needed to replay and isn't ours to publish.
      # Nor is the recorder's OpenAI organization and project.
      config.before_record do |interaction|
        interaction.response.headers.delete("Set-Cookie")
        redact_recorder_ids(interaction.response.headers)
        # A gateway can echo the session header back, so the response is redacted by name too.
        redact_session_headers(interaction.request.headers, session_headers)
        redact_session_headers(interaction.response.headers, session_headers)
      end
    end
    VCR.use_cassette(name, record: recording ? :all : :none, drop_unused_requests: recording, match_requests_on: %i[method uri], &block)
  end

  # Header names are matched in any case, as an adapter may hand them over lowercased.
  def redact_recorder_ids(headers)
    headers.each_key do |key|
      headers[key] = [ "<redacted>" ] if %w[openai-organization openai-project].include?(key.to_s.downcase)
    end
  end

  # The id of the job or call that sent a request isn't ours to publish, nor is its echo in a response.
  # Header names are matched in any case; `names` are lowercased.
  def redact_session_headers(headers, names)
    headers.each_key do |key|
      headers[key] = [ "<redacted>" ] if names.include?(key.to_s.downcase)
    end
  end

  # An EVAL_PROMPT that names no prompt is a broken setup, not the model's accuracy: stop before
  # any sample.
  def exit_on_bad_eval_prompt
    Eval::GenerationClient.eval_prompt
  rescue ArgumentError => e
    puts "INFRASTRUCTURE FAILURE!"
    puts e.message
    exit 1
  end

  # A run that measured an outage instead of the model (Eval::Outage) is no result: say so and fail.
  def exit_on_outage(eval_run)
    return unless eval_run.failed?

    puts
    puts "INFRASTRUCTURE FAILURE!"
    puts eval_run.error_message
    exit 1
  end

  desc "Run CI regression test"
  task ci_regression: %i[environment ai:installed_config] do
    exit_on_bad_eval_prompt
    dataset_name = ENV["EVAL_DATASET"] || "categorization_golden_v1"
    model = ENV["EVAL_MODEL"] || "gpt-6-luna"
    threshold = (ENV["EVAL_THRESHOLD"] || "80").to_f

    dataset = Eval::Dataset.find_by(name: dataset_name)

    unless dataset
      abort("Dataset '#{dataset_name}' not found.") if ENV["EVAL_REQUIRE_RECORDING"] == "1"

      puts "Dataset '#{dataset_name}' not found. Skipping CI regression test."
      exit 0
    end

    # EVAL_BASELINE, an accuracy measured elsewhere (CI and a fresh database have no runs), else the
    # model's last completed run.
    baseline_accuracy =
      if (raw_baseline = ENV["EVAL_BASELINE"].presence)
        Float(raw_baseline, exception: false).tap do |value|
          abort("EVAL_BASELINE must be an accuracy from 0 to 100, not #{raw_baseline.inspect}") unless value&.between?(0, 100)
        end
      else
        dataset.runs.completed.for_model(model).order(created_at: :desc).first&.metrics&.dig("accuracy")
      end

    # Run new evaluation
    eval_run = Eval::Run.prepare!(
      dataset: dataset,
      provider: "openai",
      model: model,
      name: "ci_regression_#{Time.current.to_i}"
    )

    runner = dataset.runner_class.new(eval_run)
    result = with_recorded_responses(dataset_name, model, batching: runner.batching_key) { Ai::Capsule.outside { runner.run } }
    next if result.nil?

    current_accuracy = result.metrics["accuracy"] || 0

    puts "CI Regression Test Results:"
    puts "  Model: #{model}"
    puts "  Current Accuracy: #{current_accuracy}%"

    if baseline_accuracy
      accuracy_diff = current_accuracy - baseline_accuracy
      puts "  Baseline Accuracy: #{baseline_accuracy}%"
      puts "  Difference: #{accuracy_diff > 0 ? '+' : ''}#{accuracy_diff.round(2)}%"
    end

    # Answers a dataset marks as never acceptable (a website for a private person, say) fail the
    # run whatever the accuracy. Printed after the results and before any verdict, so a run that
    # also regressed or failed still names them.
    hard_failures = result.metrics["hard_failures"].to_i
    if hard_failures > 0
      puts
      puts "HARD FAILURES!"
      puts "#{hard_failures} sample(s) answered where only null is acceptable: " \
           "#{Array(result.metrics["hard_failure_samples"]).join(", ")}"
    end

    # After the figures above, so a failed run still shows them.
    exit_on_outage(result)

    if baseline_accuracy && accuracy_diff < -5
      puts
      puts "REGRESSION DETECTED!"
      puts "Accuracy dropped by #{accuracy_diff.abs}% (threshold: 5%)"
      exit 1
    end

    if current_accuracy < threshold
      puts
      puts "BELOW THRESHOLD!"
      puts "Accuracy #{current_accuracy}% is below required #{threshold}%"
      exit 1
    end

    exit 1 if hard_failures > 0

    puts
    puts "CI Regression Test PASSED"
  end

  desc "List recent evaluation runs"
  task list_runs: :environment do
    runs = Eval::Run.order(created_at: :desc).limit(20)

    if runs.empty?
      puts "No runs found."
      next
    end

    puts "=" * 100
    puts "Recent Evaluation Runs"
    puts "=" * 100

    runs.each do |run|
      status_icon = case run.status
      when "completed" then "[OK]"
      when "failed" then "[FAIL]"
      when "running" then "[...]"
      else "[?]"
      end

      accuracy = run.metrics["accuracy"] ? "#{run.metrics['accuracy']}%" : "-"

      puts "#{status_icon} #{run.id[0..7]} | #{run.model.ljust(15)} | #{run.dataset.name.ljust(25)} | #{accuracy.rjust(8)} | #{run.created_at.strftime('%Y-%m-%d %H:%M')}"
    end
  end

  desc "Show details for a specific run"
  task :show_run, [ :run_id ] => :environment do |_t, args|
    run_id = args[:run_id] || ENV["RUN_ID"]

    if run_id.blank?
      puts "Usage: rake evals:show_run[run_id]"
      exit 1
    end

    run = Eval::Run.find_by(id: run_id) || Eval::Run.find_by("id::text LIKE ?", "#{run_id}%")

    unless run
      puts "Run not found: #{run_id}"
      exit 1
    end

    puts "=" * 80
    puts "Evaluation Run Details"
    puts "=" * 80
    puts
    puts "Run ID: #{run.id}"
    puts "Name: #{run.name}"
    puts "Dataset: #{run.dataset.name}"
    puts "Dataset version: #{run.dataset_version || "not recorded"}"
    puts "Dataset digest: #{run.dataset_digest || "not recorded"}"
    puts "Reference date: #{run.reference_date || "not recorded"}"
    puts "Model: #{run.model}"
    puts "Answering models: #{run.answering_models.join(", ").presence || "not reported"}"
    puts "Reasoning effort: #{run.reasoning_effort || "default"} (sent: #{run.reasoning_effort_sent || "default"})" if run.dataset_digest
    puts "Provider: #{run.provider}"
    puts "Status: #{run.status}"
    puts "Created: #{run.created_at}"
    puts "Duration: #{run.duration_seconds}s" if run.duration_seconds

    if run.error_message.present?
      puts
      puts "Error: #{run.error_message}"
    end

    if run.metrics.present?
      puts
      puts "Metrics:"
      run.metrics.each do |key, value|
        if value.is_a?(Hash)
          puts "  #{key}:"
          value.each { |k, v| puts "    #{k}: #{v}" }
        else
          puts "  #{key}: #{format_metric_value(value)}"
        end
      end
    end

    # Show sample of incorrect results
    incorrect = run.results.incorrect.limit(5)
    if incorrect.any?
      puts
      puts "Sample Incorrect Results (#{run.results.incorrect.count} total):"
      incorrect.each do |result|
        puts "  Sample: #{result.eval_sample_id[0..7]}"
        puts "    Expected: #{result.sample.expected_output}"
        puts "    Actual: #{result.actual_output}"
        puts
      end
    end
  end

  # =============================================================================
  # Langfuse Integration
  # =============================================================================

  namespace :langfuse do
    desc "Check Langfuse configuration"
    task check: :environment do
      begin
        client = Eval::Langfuse::Client.new

        # Obfuscate keys for display
        public_key = ENV["LANGFUSE_PUBLIC_KEY"]
        secret_key = ENV["LANGFUSE_SECRET_KEY"]

        obfuscate_key = lambda do |key|
          return "null" if key.blank?
          return "#{key[3..8]}***" if key.length <= 8
          "#{key[0..7]}...#{key[-4..-1]}"
        end

        # Determine region
        region = if ENV["LANGFUSE_HOST"].present?
          "custom (#{ENV['LANGFUSE_HOST']})"
        elsif ENV["LANGFUSE_REGION"].present?
          ENV["LANGFUSE_REGION"]
        else
          "eu (default)"
        end

        puts "✓ Langfuse credentials configured"
        puts "  🔑 Public Key: #{obfuscate_key.call(public_key)}"
        puts "  🔐 Secret Key: #{obfuscate_key.call(secret_key)}"
        puts "  🌍 Region: #{region}"

        # Try to list datasets to verify connection
        response = client.list_datasets(limit: 1)
        puts "✓ Successfully connected to Langfuse"
      rescue Eval::Langfuse::Client::ConfigurationError => e
        puts "✗ #{e.message}"
        exit 1
      rescue Eval::Langfuse::Client::ApiError => e
        puts "✗ Failed to connect to Langfuse: #{e.message}"
        exit 1
      end
    end

    desc "Upload dataset to Langfuse"
    task :upload_dataset, [ :dataset_name ] => :environment do |_t, args|
      dataset_name = args[:dataset_name] || ENV["DATASET"]

      if dataset_name.blank?
        puts "Usage: rake evals:langfuse:upload_dataset[dataset_name]"
        puts "   or: DATASET=name rake evals:langfuse:upload_dataset"
        exit 1
      end

      dataset = Eval::Dataset.find_by(name: dataset_name)

      if dataset.nil?
        puts "Error: Dataset '#{dataset_name}' not found"
        puts "Available datasets:"
        Eval::Dataset.pluck(:name).each { |n| puts "  - #{n}" }
        exit 1
      end

      puts "=" * 80
      puts "Uploading Dataset to Langfuse"
      puts "=" * 80
      puts "  Dataset: #{dataset.name}"
      puts "  Type: #{dataset.eval_type}"
      puts "  Samples: #{dataset.sample_count}"
      puts

      begin
        exporter = Eval::Langfuse::DatasetExporter.new(dataset)
        result = exporter.export

        puts
        puts "✓ Successfully uploaded dataset to Langfuse"
        puts "  Langfuse dataset name: #{result[:dataset_name]}"
        puts "  Items exported: #{result[:items_exported]}"
        puts
        puts "View in Langfuse: https://cloud.langfuse.com/project/datasets"
      rescue Eval::Langfuse::Client::ConfigurationError => e
        puts "✗ #{e.message}"
        exit 1
      rescue Eval::Langfuse::Client::ApiError => e
        puts "✗ Langfuse API error: #{e.message}"
        exit 1
      end
    end

    desc "Run experiment in Langfuse"
    task :run_experiment, [ :dataset_name, :model ] => %i[environment ai:installed_config] do |_t, args|
      exit_on_bad_eval_prompt
      dataset_name = args[:dataset_name] || ENV["DATASET"]
      model = args[:model] || ENV["MODEL"] || "gpt-4.1"
      provider = ENV["PROVIDER"] || "openai"
      run_name = ENV["RUN_NAME"]

      if dataset_name.blank?
        puts "Usage: rake evals:langfuse:run_experiment[dataset_name,model]"
        puts "   or: DATASET=name MODEL=gpt-4.1 rake evals:langfuse:run_experiment"
        puts
        puts "Optional environment variables:"
        puts "  PROVIDER=openai (default)"
        puts "  RUN_NAME=custom_run_name"
        exit 1
      end

      dataset = Eval::Dataset.find_by(name: dataset_name)

      if dataset.nil?
        puts "Error: Dataset '#{dataset_name}' not found"
        puts "Available datasets:"
        Eval::Dataset.pluck(:name).each { |n| puts "  - #{n}" }
        exit 1
      end

      unless Eval::Langfuse::ExperimentRunner::SUPPORTED_EVAL_TYPES.include?(dataset.eval_type)
        puts "Error: Langfuse experiments don't run #{dataset.eval_type} datasets yet " \
             "(supported: #{Eval::Langfuse::ExperimentRunner::SUPPORTED_EVAL_TYPES.join(", ")})"
        exit 1
      end

      puts "=" * 80
      puts "Running Langfuse Experiment"
      puts "=" * 80
      puts "  Dataset: #{dataset.name} (#{dataset.sample_count} samples)"
      puts "  Type: #{dataset.eval_type}"
      puts "  Model: #{model}"
      puts "  Provider: #{provider}"
      puts

      begin
        runner = Eval::Langfuse::ExperimentRunner.new(
          dataset,
          model: model,
          provider: provider
        )

        start_time = Time.current
        result = Ai::Capsule.outside { runner.run(run_name: run_name) }
        duration = (Time.current - start_time).round(1)

        puts
        puts "=" * 80
        puts "Experiment Complete"
        puts "=" * 80
        puts "  Run Name: #{result[:run_name]}"
        puts "  Duration: #{duration}s"
        puts
        puts "Results:"
        puts "  Accuracy: #{result[:metrics][:accuracy]}%"
        puts "  Correct: #{result[:metrics][:correct]}/#{result[:metrics][:total]}"
        puts "  Avg Latency: #{result[:metrics][:avg_latency_ms]}ms"
        puts
        puts "View in Langfuse:"
        puts "  Dataset: https://cloud.langfuse.com/project/datasets"
        puts "  Traces: https://cloud.langfuse.com/project/traces"
      rescue Eval::Langfuse::Client::ConfigurationError => e
        puts "✗ #{e.message}"
        exit 1
      rescue Eval::Langfuse::Client::ApiError => e
        puts "✗ Langfuse API error: #{e.message}"
        exit 1
      rescue => e
        puts "✗ Error: #{e.message}"
        puts e.backtrace.first(5).join("\n") if ENV["DEBUG"]
        exit 1
      end
    end

    desc "List datasets in Langfuse"
    task list_datasets: :environment do
      begin
        client = Eval::Langfuse::Client.new
        response = client.list_datasets(limit: 100)

        datasets = response["data"] || []

        if datasets.empty?
          puts "No datasets found in Langfuse."
          puts "Upload a dataset with: rake evals:langfuse:upload_dataset[dataset_name]"
          next
        end

        puts "=" * 80
        puts "Langfuse Datasets"
        puts "=" * 80
        puts

        datasets.each do |ds|
          puts "  #{ds['name']}"
          puts "    Description: #{ds['description']}" if ds["description"].present?
          puts "    Created: #{ds['createdAt']}"
          puts "    Metadata: #{ds['metadata']}" if ds["metadata"].present?
          puts
        end
      rescue Eval::Langfuse::Client::ConfigurationError => e
        puts "✗ #{e.message}"
        exit 1
      rescue Eval::Langfuse::Client::ApiError => e
        puts "✗ Langfuse API error: #{e.message}"
        exit 1
      end
    end
  end

  desc "Export manually categorized transactions as golden data"
  task :export_manual_categories, [ :family_id ] => :environment do |_t, args|
    family_id = args[:family_id] || ENV["FAMILY_ID"]
    output_path = ENV["OUTPUT"] || "db/eval_data/categorization_manual_export.yml"
    limit = (ENV["LIMIT"] || 500).to_i

    if family_id.blank?
      puts "Usage: rake evals:export_manual_categories[family_id]"
      puts "   or: FAMILY_ID=uuid rake evals:export_manual_categories"
      puts
      puts "Optional environment variables:"
      puts "  OUTPUT=path/to/output.yml (default: db/eval_data/categorization_manual_export.yml)"
      puts "  LIMIT=500 (default: 500)"
      exit 1
    end

    family = Family.find_by(id: family_id)

    if family.nil?
      puts "Error: Family '#{family_id}' not found"
      exit 1
    end

    puts "=" * 80
    puts "Exporting Manually Categorized Transactions"
    puts "=" * 80
    puts "  Family: #{family.name}"
    puts "  Output: #{output_path}"
    puts "  Limit: #{limit}"
    puts

    # Find transactions that have:
    # 1. A category assigned
    # 2. locked_attributes contains "category_id" (meaning user manually set it)
    # 3. No DataEnrichment record for category_id (meaning it wasn't set by AI/rules/etc)
    manually_categorized = Transaction
      .joins(:entry)
      .joins("INNER JOIN accounts ON accounts.id = entries.account_id")
      .where(accounts: { family_id: family_id })
      .where.not(category_id: nil)
      .where("transactions.locked_attributes ? 'category_id'")
      .where.not(
        id: DataEnrichment
          .where(enrichable_type: "Transaction", attribute_name: "category_id")
          .select(:enrichable_id)
      )
      .includes(:category, entry: :account)
      .limit(limit)

    count = manually_categorized.count

    if count == 0
      puts "No manually categorized transactions found."
      puts
      puts "Manually categorized transactions are those where:"
      puts "  - User set a category manually (locked_attributes contains 'category_id')"
      puts "  - Category was NOT set by AI, rules, or data enrichment sources"
      exit 0
    end

    puts "Found #{count} manually categorized transactions"
    puts

    # Build category context from family's categories
    categories = family.categories.includes(:parent).map do |cat|
      {
        "id" => cat.id.to_s,
        "name" => cat.name,
        "classification" => cat.classification,
        "is_subcategory" => cat.subcategory?,
        "parent_id" => cat.parent_id&.to_s
      }.compact
    end

    # Build samples
    samples = manually_categorized.map.with_index do |txn, idx|
      entry = txn.entry
      sample_id = "manual_#{idx + 1}"

      {
        "id" => sample_id,
        "difficulty" => "manual",
        "tags" => [ txn.category.name.parameterize.underscore, "manual_export" ],
        "input" => {
          "id" => txn.id.to_s,
          "amount" => entry.amount.to_f.abs,
          "classification" => entry.classification,
          "description" => entry.name
        },
        "expected" => {
          "category_name" => txn.category.name
        }
      }
    end

    # Build output structure
    output = {
      "name" => "categorization_manual_export",
      "description" => "Golden dataset exported from manually categorized user transactions",
      "eval_type" => "categorization",
      "version" => "1.0",
      "metadata" => {
        "created_at" => Time.current.strftime("%Y-%m-%d"),
        "source" => "manual_export",
        "family_id" => family_id,
        "exported_count" => samples.size
      },
      "context" => {
        "categories" => categories
      },
      "samples" => samples
    }

    # Write to file
    FileUtils.mkdir_p(File.dirname(output_path))
    File.write(output_path, output.to_yaml)

    puts "✓ Successfully exported #{samples.size} samples"
    puts "  Difficulty: manual"
    puts
    puts "Output written to: #{output_path}"
    puts
    puts "To import this dataset, run:"
    puts "  rake evals:import_dataset[#{output_path}]"
  end

  private

    # Bayes is trained per-family rather than called as a provider, so it needs
    # its own runner regardless of the dataset's eval_type.
    def runner_class_for(dataset, provider)
      return Eval::Runners::BayesRunner if provider.to_s == "bayes"

      dataset.runner_class
    end

    # A run restricted to one side of the train/test split. Only set when asked
    # for: an unsplit run still evaluates the whole dataset, which is what the
    # existing single-provider benchmarks do.
    # Rake binds only the arguments a task declares, so `rake 'x[a,b,c]'` on a
    # two-argument task puts "c" in `extras` rather than dropping it. Reading
    # both means the comma form works for any number of ids and the CLI needs
    # no second separator.
    def run_ids_from(value, extras, env_key)
      ids = value.present? ? [ value, *extras ] : ENV[env_key].to_s.split(",")

      ids.map(&:strip).reject(&:blank?)
    end

    # All-or-nothing: `where(id: ids)` returns whatever matched, so a single
    # mistyped id would quietly narrow the report rather than fail, and the
    # output gives no hint that a run is missing. Comparing like for like
    # against ids the caller asked for by name is the only way to tell the
    # difference between "this run scored badly" and "this run was never read".
    def runs_for!(ids)
      runs = Eval::Run.where(id: ids).to_a
      missing = ids - runs.map(&:id)

      if missing.any?
        puts "Error: no run found for #{missing.join(', ')}"
        exit 1
      end

      runs
    end

    def split_config
      role = ENV["SPLIT_ROLE"].presence
      return {} if role.blank?

      {
        "split_role" => role,
        "split_seed" => (ENV["SPLIT_SEED"].presence || Eval::Runners::SampleSplit::DEFAULT_SEED).to_i,
        "split_ratio" => (ENV["SPLIT_RATIO"].presence || Eval::Runners::SampleSplit::DEFAULT_TRAIN_RATIO).to_f
      }
    end

    def format_metric_value(value)
      case value
      when nil
        # Distinguishes "the provider reported nothing" from a measured zero.
        # Printing a bare blank reads as a value of none, which for cost is the
        # difference between free and unmeasured.
        "not reported"
      when Float
        format_metric_float(value)
      when BigDecimal
        format_metric_float(value.to_f)
      else
        value
      end
    end

    # Per-sample costs run around 1e-5, which 4 decimal places renders as 0.0 —
    # reporting a paid provider as free. Small magnitudes keep more places.
    def format_metric_float(value)
      return value.round(4) if value.zero? || value.abs >= 0.01

      value.round(8)
    end
end
