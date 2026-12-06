require "test_helper"

class Import::BankStatementCsvTest < ActiveSupport::TestCase
  test "parse_bank_amount handles EU thousands and euro suffix" do
    assert_equal BigDecimal("1234.56"), Import::BankStatementCsv.parse_bank_amount("1.234,56 €")
    assert_equal BigDecimal("-109.6"), Import::BankStatementCsv.parse_bank_amount("-109,60 €")
    assert_equal BigDecimal("400.0"), Import::BankStatementCsv.parse_bank_amount("400.00 €")
    assert_equal BigDecimal("-45.2"), Import::BankStatementCsv.parse_bank_amount("(45.20)")
    assert_nil Import::BankStatementCsv.parse_bank_amount("")
    assert_nil Import::BankStatementCsv.parse_bank_amount("-")
  end

  test "parse_bank_date normalizes dmy iso and datetime" do
    assert_equal "2026-07-31", Import::BankStatementCsv.parse_bank_date("31/07/2026")
    assert_equal "2026-08-01", Import::BankStatementCsv.parse_bank_date("2026-08-01 09:00:01")
    assert_equal "2026-08-01", Import::BankStatementCsv.parse_bank_date("2026-08-01")
    assert_nil Import::BankStatementCsv.parse_bank_date("")
  end

  test "detect_separator prefers semicolon when more frequent" do
    assert_equal ";", Import::BankStatementCsv.detect_separator("Operazione;Descrizione;Uscite;Entrate")
    assert_equal ",", Import::BankStatementCsv.detect_separator("Type,Product,Amount,State")
  end

  test "strip_bom removes utf-8 bom" do
    assert_equal "Operazione", Import::BankStatementCsv.strip_bom("\uFEFFOperazione")
  end
end
