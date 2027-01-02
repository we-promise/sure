require "test_helper"

class Eval::RunTest < ActiveSupport::TestCase
  setup do
    @dataset = Eval::Dataset.create!(name: "test_run_#{SecureRandom.hex(4)}", eval_type: "merchant_enhancement", version: "1.0")
    @dataset.samples.create!(input_data: { "name" => "Netflix" }, expected_output: { "business_url" => "netflix.com" }, difficulty: "easy")
  end

  test "a new run keeps the day it was created as its reference date, beside its other settings" do
    run = with_env_overrides("EVAL_REFERENCE_DATE" => nil) do
      travel_to(Time.zone.local(2026, 3, 31, 23, 59)) { prepare(provider_config: { "split_role" => "test" }) }
    end

    assert_equal({ "split_role" => "test", "reference_date" => "2026-03-31" }, run.reload.provider_config)
  end

  test "EVAL_REFERENCE_DATE fixes the reference date" do
    with_env_overrides("EVAL_REFERENCE_DATE" => "2026-10-15") { assert_equal "2026-10-15", prepare.reference_date }
  end

  test "an EVAL_REFERENCE_DATE that isn't a full date creates no run" do
    [ "soon", "2026-02-30", "--10-15", "2026-10" ].each do |value|
      with_env_overrides("EVAL_REFERENCE_DATE" => value) do
        assert_no_difference -> { Eval::Run.count } do
          error = assert_raises(ArgumentError) { prepare }
          assert_match "not #{value.inspect}", error.message
        end
      end
    end
  end

  test "a run keeps the dataset version and digest it was created with" do
    import(version: "1.0", website: "netflix.com")
    run = prepare(dataset: imported)
    digest = imported.content_digest

    import(version: "1.1", website: "netflix.de")

    assert_equal [ "1.0", digest ], run.reload.values_at(:dataset_version, :dataset_digest)
    assert_not_equal digest, imported.content_digest
  end

  test "the summary shows what was measured, and nothing for a run from before it was recorded" do
    run = prepare(reference_date: Date.new(2026, 10, 15), answering_models: [ "gpt-4.1-2025-04-14" ], reasoning_effort: "low")
    old = Eval::Run.create!(dataset: @dataset, provider: "openai", model: "gpt-4.1", status: "completed")
    fields = %i[dataset_version dataset_digest reference_date reasoning_effort reasoning_effort_sent answering_models]

    assert_equal [ "1.0", @dataset.content_digest, "2026-10-15", "low", nil, [ "gpt-4.1-2025-04-14" ] ], run.summary.values_at(*fields)
    assert_equal [ nil, nil, nil, nil, nil, [] ], old.summary.values_at(*fields)
  end

  private
    def prepare(dataset: @dataset, **attributes)
      Eval::Run.prepare!(dataset:, provider: "openai", model: "gpt-4.1", name: "test_run", **attributes)
    end

    def imported = Eval::Dataset.find_by!(name: "#{@dataset.name}_imported")

    def import(version:, website:)
      Tempfile.create([ "dataset", ".yml" ]) do |file|
        file.write({ "name" => "#{@dataset.name}_imported", "eval_type" => "merchant_enhancement", "version" => version,
                     "samples" => [ { "input" => { "name" => "Netflix" }, "expected" => { "business_url" => website } } ] }.to_yaml)
        file.flush
        Eval::Dataset.import_from_yaml(file.path)
      end
    end
end
