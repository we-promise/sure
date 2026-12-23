require "test_helper"
require "rubocop"
require Rails.root.join("lib/rubocop/cop/sure/ai_outside_capsule")

class RuboCop::Cop::Sure::AiOutsideCapsuleTest < ActiveSupport::TestCase
  ALLOWED = [ "app/models/eval/**/*.rb", "lib/tasks/evals.rake" ].freeze
  CAPSULE = "app/models/ai/capsule.rb"
  JOB = "app/jobs/application_job.rb"

  test "flags an opt-out outside evals" do
    [ "Ai::Capsule.outside { generation.call }", "Ai::Capsule&.outside { generation.call }",
      "::Ai::Capsule.outside { generation.call }" ].each do |source|
      assert_equal 1, offenses(source).size, source
    end
    assert_includes offenses("Ai::Capsule.outside { }").first.message, "ai-pipeline.md"
  end

  test "flags every other way of setting the capsule's mark" do
    [ "Ai::Capsule.within(queue) { generation.call }", "Ai::Capsule&.within(queue) { }", "::Ai::Capsule.within(queue) { }",
      "Ai::Capsule.enter", "Ai::Capsule&.enter(:inside)", "Ai::Capsule.leave", "Ai::Capsule.mark(:inside) { }",
      "Fiber[:ai_capsule] = :inside", "::Fiber[:ai_capsule] = :outside", "Fiber[:ai_capsule_stack] = []" ].each do |source|
      found = offenses(source)
      assert_equal 1, found.size, source
      assert_includes found.first.message, "ApplicationJob", source
    end
  end

  test "within is allowed only where ApplicationJob marks its jobs" do
    assert_empty offenses("Ai::Capsule.within(queue_name) { }", path: JOB)
    assert_equal 1, offenses("Ai::Capsule.outside { }", path: JOB).size
    assert_equal 1, offenses("Ai::Capsule.within(queue_name) { }", path: "app/jobs/other_job.rb").size
  end

  test "leaves other capsule and fiber calls alone" do
    [ "Ai::Capsule.inside?", "Ai::Capsule.check!", "Capsule.outside { generation.call }", "Capsule.enter",
      "Fiber[:ai_capsule]", "Fiber[:ai_call_context] = context",
      "Ai::Config.with(config) { generation.call }" ].each { |source| assert_empty offenses(source), source }
  end

  test "the allowlist is only the eval runner, its rake tasks and the capsule itself" do
    config = YAML.load_file(Rails.root.join(".rubocop.yml")).fetch("Sure/AiOutsideCapsule")

    assert_equal ALLOWED + [ CAPSULE ], config.fetch("Exclude")
    assert_equal [ JOB ], config.fetch("AllowedWithinPaths")
    assert_includes config.fetch("Include"), "lib/**/*.rake"
    assert Rails.root.join(JOB).read.include?("Ai::Capsule.within"), "#{JOB} no longer marks jobs"
  end

  test "each allowlist pattern still needs the opt-out" do
    ALLOWED.each do |pattern|
      paths = Rails.root.glob(pattern)
      assert_not_empty paths, "#{pattern} matches no files"
      assert paths.any? { _1.read.include?("Ai::Capsule.outside") }, "#{pattern} no longer uses Ai::Capsule.outside"
    end
  end

  private
    def offenses(source, path: "app/models/test.rb")
      settings = { "Enabled" => true, "AllowedWithinPaths" => [ JOB ] }
      config = RuboCop::Config.new({ "Sure/AiOutsideCapsule" => settings }, Rails.root.join(".rubocop.yml").to_s)
      cop = RuboCop::Cop::Sure::AiOutsideCapsule.new(config)
      processed = RuboCop::ProcessedSource.new(source, RUBY_VERSION.to_f, Rails.root.join(path).to_s)
      report = RuboCop::Cop::Commissioner.new([ cop ], [], raise_error: true).investigate(processed)
      assert_empty report.errors
      report.offenses
    end
end
