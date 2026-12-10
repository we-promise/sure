require "test_helper"

class Import::PreflightBankCsvTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = accounts(:depository)
  end

  test "preflight accepts english Revolut CSV via bank aliases" do
    csv = file_fixture("imports/revolut_en.csv").read
    result = Import::Preflight.new(
      family: @family,
      params: {
        type: "RevolutImport",
        raw_file_content: csv,
        account_id: @account.id
      }
    ).call

    assert_equal :ok, result.status, result.payload.inspect
    data = result.payload.fetch(:data)
    assert_equal true, data[:valid], data[:errors].inspect
    assert_empty data[:missing_required_headers]
  end

  test "preflight accepts Mediolanum CSV with preamble" do
    csv = file_fixture("imports/mediolanum.csv").read
    result = Import::Preflight.new(
      family: @family,
      params: {
        type: "MediolanumImport",
        raw_file_content: csv,
        account_id: @account.id
      }
    ).call

    assert_equal :ok, result.status, result.payload.inspect
    data = result.payload.fetch(:data)
    assert_equal true, data[:valid], data[:errors].inspect
    assert data[:stats][:rows_count].positive?
  end
end
