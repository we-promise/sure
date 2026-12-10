require "test_helper"

class Rule::SafeRegexTest < ActiveSupport::TestCase
  test "an ordinary pattern is accepted" do
    assert_nil Rule::SafeRegex.error_for('^amzn\s+mktp')
    assert_nil Rule::SafeRegex.error_for("(coffee|tea) shop$")
  end

  test "a nested-quantifier pattern is accepted because Postgres runs it in linear time" do
    assert_nil Rule::SafeRegex.error_for("(a+)+$")

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    matched = ActiveRecord::Base.connection.select_value(
      ActiveRecord::Base.sanitize_sql_array([ "SELECT ? ~* ?", "#{'a' * 30_000}b", "(a+)+$" ])
    )
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal false, matched
    assert_operator elapsed, :<, 1.0
  end

  test "blank and whitespace-only patterns are refused" do
    assert_equal :blank, Rule::SafeRegex.error_for(nil)
    assert_equal :blank, Rule::SafeRegex.error_for("   ")
  end

  test "length is capped at the boundary" do
    assert_nil Rule::SafeRegex.error_for("a" * Rule::SafeRegex::MAX_LENGTH)
    assert_equal :too_long, Rule::SafeRegex.error_for("a" * (Rule::SafeRegex::MAX_LENGTH + 1))
  end

  test "back-references are refused" do
    assert_equal :backreference, Rule::SafeRegex.error_for('(a*)*\1c')
    assert_equal :backreference, Rule::SafeRegex.error_for('(x)(y)\2')
  end

  test "an escaped backslash followed by a digit is not a back-reference" do
    assert_nil Rule::SafeRegex.error_for('a\\\\1')
  end

  test "a pattern Postgres rejects is refused at save time, not at run time" do
    assert_equal :invalid, Rule::SafeRegex.error_for("(")
    assert_equal :invalid, Rule::SafeRegex.error_for("[a-")
  end

  # Postgres needs a few milliseconds of CPU to give up on this pattern, so under
  # a loaded suite the probe's time limit could fire first. A statement_timeout
  # of 0 lifts the limit here: this test is about Postgres' verdict, the next
  # one about the limit.
  test "a pattern Postgres calls too complex is refused" do
    stub_const(Rule::SafeRegex, :PROBE_TIMEOUT_MS, 0) do
      assert_equal :invalid, Rule::SafeRegex.error_for("^(a{1,255}){1,255}(b)")
    end
  end

  test "a pattern whose probe runs out of time is refused as too complex" do
    Rule::SafeRegex.stubs(:with_timeout).raises(Rule::SafeRegex::TimeoutError)

    assert_equal :too_complex, Rule::SafeRegex.error_for("abc")
  end

  test "a database error that is not a regex error is not reported as an invalid pattern" do
    ActiveRecord::Base.connection.stubs(:select_value).raises(ActiveRecord::StatementInvalid.new("connection lost"))

    assert_raises(ActiveRecord::StatementInvalid) { Rule::SafeRegex.error_for("abc") }
  end

  test "invalid_pattern_error? is true only for Postgres rejecting the pattern" do
    assert Rule::SafeRegex.invalid_pattern_error?(invalid_regex_statement_invalid)
    assert_not Rule::SafeRegex.invalid_pattern_error?(ActiveRecord::StatementInvalid.new("connection lost"))
    assert_not Rule::SafeRegex.invalid_pattern_error?(Rule::SafeRegex::TimeoutError.new("timed out"))
  end

  test "a failed probe inside an open transaction does not poison it" do
    ActiveRecord::Base.transaction do
      assert_equal :invalid, Rule::SafeRegex.error_for("(")
      assert_equal 1, ActiveRecord::Base.connection.select_value("SELECT 1")
    end
  end

  test "with_timeout raises TimeoutError when the statement outlives the limit" do
    assert_raises(Rule::SafeRegex::TimeoutError) do
      Rule::SafeRegex.with_timeout(20) { ActiveRecord::Base.connection.execute("SELECT pg_sleep(1)") }
    end
  end

  test "with_timeout leaves the limit off once the block returns" do
    Rule::SafeRegex.with_timeout(20) { ActiveRecord::Base.connection.execute("SELECT 1") }

    assert_nothing_raised { ActiveRecord::Base.connection.execute("SELECT pg_sleep(0.05)") }
  end

  private
    # Mimics ActiveRecord wrapping Postgres' pattern reject (SQLSTATE 2201B).
    def invalid_regex_statement_invalid
      begin
        raise PG::InvalidRegularExpression, "invalid regular expression"
      rescue PG::InvalidRegularExpression
        raise ActiveRecord::StatementInvalid, "PG::InvalidRegularExpression"
      end
    rescue ActiveRecord::StatementInvalid => e
      e
    end
end
