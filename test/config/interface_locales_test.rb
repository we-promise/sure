require "test_helper"
require "open3"

class InterfaceLocalesTest < ActiveSupport::TestCase
  test "an unset, blank or unrecognized setting leaves all languages available" do
    [ nil, "  , ", "unknown" ].each do |value|
      assert_nil InterfaceLocales.parse(value)
    end
    Rails.configuration.x.stubs(:interface_locales).returns(nil)
    assert_equal I18n.available_locales, InterfaceLocales.available
  end

  test "normalizes regional codes, drops duplicates and always includes English" do
    assert_equal %i[en fr pt-BR], InterfaceLocales.parse(" FR , pt_br, pt-BR, invalid ")
  end

  test "reports unrecognized codes even when none were selected" do
    ignored = nil
    locales = InterfaceLocales.parse("pt, PT") { |codes| ignored = codes }

    assert_nil locales
    assert_equal %w[pt], ignored
  end

  test "resolves the first enabled language or falls back to the default" do
    InterfaceLocales.stubs(:available).returns(%i[en fr])

    assert_equal :fr, InterfaceLocales.resolve("de", "fr")
    assert_equal :en, InterfaceLocales.resolve(nil, "de")
  end

  test "existing preferences stay valid but new choices must be enabled" do
    user = users(:family_admin)
    family = user.family
    InterfaceLocales.stubs(:available).returns(%i[en fr])
    user.update!(locale: "fr")
    family.update!(locale: "fr")
    InterfaceLocales.stubs(:available).returns(%i[en])

    [ user, family ].each do |record|
      assert record.valid?, record.errors.full_messages.inspect
      record.locale = "de"
      assert_not record.valid?
      assert record.errors.of_kind?(:locale, :inclusion)
      record.locale = "en"
      assert record.valid?, record.errors.full_messages.inspect
    end
  end

  test "restricted boot skips unused translations and keeps names used to recognize saved data" do
    script = <<~'RUBY'
      abort "unexpected languages" unless InterfaceLocales.available.sort == %i[en fr].sort
      abort "excluded view loaded" if I18n.exists?("sessions.new.submit", :de, fallback: false)
      abort "missing French" unless I18n.exists?("sessions.new.submit", :fr, fallback: false)
      abort "missing fallback" unless I18n.t("sessions.new.submit", locale: :de) == I18n.t("sessions.new.submit", locale: :en)
      %w[
        models.category.defaults.fees
        models.category.uncategorized
        models.category.other_investments
        models.category.investment_contributions
        transactions.unknown_name
      ].each do |key|
        abort "lost #{key}" unless I18n.exists?(key, :de, fallback: false)
      end
    RUBY

    output, errors, status = Open3.capture3({ "SURE_LOCALES" => "fr,pt" }, RbConfig.ruby, "-r./config/environment", "-e", script, chdir: Rails.root)
    assert status.success?, "#{output}\n#{errors}"
    assert_includes errors, 'SURE_LOCALES ignored unsupported language codes: "pt"'
  end
end
