require "test_helper"

class ComposeExampleTest < ActiveSupport::TestCase
  setup do
    @services = YAML.load_file(Rails.root.join("compose.example.yml"), aliases: true)["services"]
  end

  test "web and worker read .env when there is one" do
    %w[web worker].each do |name|
      assert_equal [ { "path" => ".env", "required" => false } ], @services.dig(name, "env_file"), name
    end
  end

  # .env sets the host's PORT, and env_file would hand it to Puma as well.
  test "web listens on the port its mapping points at, whatever PORT is in .env" do
    container_port = @services.dig("web", "ports").sole.split(":").last

    assert_equal container_port, @services.dig("web", "environment", "PORT").to_s
  end
end
