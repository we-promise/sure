require "test_helper"

class MoneyMoneyImport::SourceTest < ActiveSupport::TestCase
  PASS = "correct horse battery staple"

  setup do
    @source = MoneyMoneyImport::Source.new(path: "/tmp/mm.sqlite", password: PASS)
  end

  def stub_run(stdout: "rowid,name\n1,Checking\n", stderr: "", success: true)
    Open3.expects(:capture3).returns([ stdout, stderr, stub(success?: success) ])
  end

  test "never puts the passphrase in argv" do
    Open3.expects(:capture3).with do |*args|
      # Visible to every user through `ps`, so the key must not be there.
      assert_not_includes args, PASS
      true
    end.returns([ "rowid\n1\n", "", stub(success?: true) ])

    @source.rows("SELECT rowid FROM accounts")
  end

  test "passes the passphrase on stdin only" do
    captured = nil
    Open3.expects(:capture3).with do |*args|
      captured = args.last[:stdin_data]
      true
    end.returns([ "rowid\n1\n", "", stub(success?: true) ])

    @source.rows("SELECT rowid FROM accounts")

    assert_includes captured, "PRAGMA key="
    assert_includes captured, PASS
  end

  test "escapes a quote in the passphrase" do
    source = MoneyMoneyImport::Source.new(path: "/tmp/mm.sqlite", password: "pa'ss")
    captured = nil
    Open3.expects(:capture3).with do |*args|
      captured = args.last[:stdin_data]
      true
    end.returns([ "", "", stub(success?: true) ])

    source.rows("SELECT 1")

    assert_includes captured, "PRAGMA key='pa''ss'"
  end

  test "returns rows keyed by column name" do
    stub_run

    rows = @source.rows("SELECT rowid, name FROM accounts")

    assert_equal [ { "rowid" => "1", "name" => "Checking" } ], rows
  end

  test "refuses a statement that could write" do
    assert_raises(MoneyMoneyImport::Source::StatementRejected) do
      @source.rows("DELETE FROM accounts")
    end
  end

  test "refuses a pragma masquerading as a select" do
    assert_raises(MoneyMoneyImport::Source::StatementRejected) do
      @source.rows("PRAGMA key='x'")
    end
  end

  test "a failed open raises WrongPassword with the driver message" do
    stub_run(stdout: "", stderr: "Error: file is not a database", success: false)

    error = assert_raises(MoneyMoneyImport::Source::WrongPassword) do
      @source.rows("SELECT 1")
    end
    assert_includes error.message, "file is not a database"
  end

  test "a failed open never echoes the passphrase" do
    stub_run(stdout: "", stderr: "Error: file is not a database", success: false)

    error = assert_raises(MoneyMoneyImport::Source::WrongPassword) do
      @source.rows("SELECT 1")
    end
    assert_not_includes error.message, PASS
  end

  test "inspect does not reveal the passphrase" do
    assert_not_includes @source.inspect, PASS
  end

  test "a missing binary is reported as a source error" do
    Open3.expects(:capture3).raises(Errno::ENOENT)

    assert_raises(MoneyMoneyImport::Source::Error) do
      @source.rows("SELECT 1")
    end
  end

  # sqlcipher's shell prints a bare "ok" on stdout after a successful
  # `PRAGMA key`. Treating it as the CSV header made every real read raise
  # CSV::MalformedCSVError, which the upload path did not rescue.
  test "the ok line sqlcipher prints after the pragma is not the header" do
    stub_run(stdout: "ok\nrowid,name\n1,Checking\n")

    rows = @source.rows("SELECT rowid, name FROM accounts")

    assert_equal [ { "rowid" => "1", "name" => "Checking" } ], rows
  end

  test "the pragma's own output is sent to /dev/null" do
    captured = nil
    Open3.expects(:capture3).with do |*args|
      captured = args.last[:stdin_data]
      true
    end.returns([ "rowid\n1\n", "", stub(success?: true) ])

    @source.rows("SELECT rowid FROM accounts")

    assert_includes captured, ".output /dev/null"
    assert_includes captured, ".output stdout"
  end

  test "a non-CSV answer becomes a Source error instead of escaping" do
    stub_run(stdout: "ok\n\"unterminated\n")

    assert_raises(MoneyMoneyImport::Source::Error) do
      @source.rows("SELECT 1 AS n")
    end
  end

  # A wrong passphrase and a statement the database refuses both end as a nonzero
  # exit; only the first is worth asking the person to retype.
  test "a query failure is not reported as a wrong passphrase" do
    source = MoneyMoneyImport::Source.new(path: "unused", password: "secret")

    assert_kind_of MoneyMoneyImport::Source::WrongPassword,
      source.send(:failure, "SELECT 1", "Error: file is encrypted or is not a database")
    assert_kind_of MoneyMoneyImport::Source::StatementRejected,
      source.send(:failure, "SELECT 1", "Error: no such table: transactions")
  end
end
