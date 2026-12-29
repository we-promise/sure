require "test_helper"
require "open3"

class OptionalGemsTest < ActiveSupport::TestCase
  test "eager loading the application leaves optional clients available on demand" do
    # Other tests may already have used a client, so check a fresh process.
    script = <<~'RUBY'
      Rails.application.eager_load!
      %i[Anthropic Octokit OpenAI PDF Plaid Stripe].each do |name|
        abort "#{name} loaded at boot" unless Object.autoload?(name)
      end

      [Anthropic::Client, Octokit::Client, OpenAI::Client, PDF::Reader, Plaid::PlaidApi, Stripe::StripeClient]
    RUBY

    output, status = Open3.capture2e(RbConfig.ruby, "-r./config/environment", "-e", script, chdir: Rails.root)
    assert status.success?, output
  end
end
