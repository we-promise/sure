require "test_helper"

# compose.example.yml passes .env to the app, and .env.example lists these
# with no value, which arrives as an empty string rather than as unset.
class BlankEnvDefaultsTest < ActiveSupport::TestCase
  test "blank brand variables keep the default names" do
    config = Rails.application.config.x
    names = [ config.product_name, config.brand_name ]

    with_env_overrides("PRODUCT_NAME" => "", "BRAND_NAME" => "") do
      load Rails.root.join("config/initializers/brand.rb")
      assert_equal %w[Sure FOSS], [ config.product_name, config.brand_name ]
    end
  ensure
    config.product_name, config.brand_name = names
  end

  test "a blank EMAIL_SENDER keeps the default sender" do
    assert_includes sender("EMAIL_SENDER" => ""), "<sender@sure.local>"
    assert_includes sender("EMAIL_SENDER" => "me@example.com"), "<me@example.com>"
  end

  private
    # The sender is read when the class loads, so load a copy of it.
    def sender(env)
      with_env_overrides(env) do
        copy = self.class.const_set(:MailerCopy, Module.new)
        copy.module_eval(Rails.root.join("app/mailers/application_mailer.rb").read)
        copy::ApplicationMailer.default[:from]
      end
    ensure
      self.class.send(:remove_const, :MailerCopy)
    end
end
