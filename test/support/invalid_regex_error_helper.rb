module InvalidRegexErrorHelper
  # An ActiveRecord::StatementInvalid with the cause Postgres gives when it
  # rejects a regular expression (SQLSTATE 2201B), without running a pattern.
  def invalid_regex_error(message = "invalid regular expression")
    raise PG::InvalidRegularExpression, message
  rescue PG::InvalidRegularExpression => pg_error
    begin
      raise ActiveRecord::StatementInvalid, "PG::InvalidRegularExpression: #{pg_error.message}"
    rescue ActiveRecord::StatementInvalid => error
      error
    end
  end
end
