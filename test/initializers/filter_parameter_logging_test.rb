require "test_helper"

class FilterParameterLoggingTest < ActiveSupport::TestCase
  setup do
    @filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
  end

  # MFA codes, OAuth/bank authorization codes and the desktop SSO exchange all
  # arrive as a bare "code" and are credentials until they are spent.
  test "filters one-time codes and other bearer values from logs" do
    filtered = @filter.filter(
      code: "123456",
      linking_code: "abc",
      invite_code: "deadbeef",
      user: { invite_code: "deadbeef" },
      simplefin_item: { access_url: "https://user:secret@bridge.example/simplefin" }
    )

    assert_equal "[FILTERED]", filtered[:code]
    assert_equal "[FILTERED]", filtered[:linking_code]
    assert_equal "[FILTERED]", filtered[:invite_code]
    assert_equal "[FILTERED]", filtered.dig(:user, :invite_code)
    assert_equal "[FILTERED]", filtered.dig(:simplefin_item, :access_url)
  end

  test "keeps descriptive codes readable" do
    filtered = @filter.filter(currency_code: "EUR", country_code: "DE", postal_code: "10115")

    assert_equal "EUR", filtered[:currency_code]
    assert_equal "DE", filtered[:country_code]
    assert_equal "10115", filtered[:postal_code]
  end

  # The scheme is not asserted: with encryption configured, Rails adds the
  # unanchored "account.account_identifier" filter, which also hides
  # account_identifier_scheme. That is harmless, the scheme is only a code.
  test "filters account identification but not the remove flag" do
    filtered = @filter.filter(account: {
      account_identifier: "DE89370400440532013000", account_identifier_scheme: "IBAN", # pipelock:ignore IBAN
      bank_bic: "COBADEFFXXX", bank_clearing_member_id: "062000", remove_account_identifier: "1"
    })

    assert_equal "[FILTERED]", filtered.dig(:account, :account_identifier)
    assert_equal "[FILTERED]", filtered.dig(:account, :bank_bic)
    assert_equal "[FILTERED]", filtered.dig(:account, :bank_clearing_member_id)
    assert_equal "1", filtered.dig(:account, :remove_account_identifier)
  end
end
