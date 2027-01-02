module SqlQueryCapture
  def capture_sql_queries
    queries = []
    callback = lambda do |_name, _started, _finished, _unique_id, payload|
      next if payload[:cached]
      next if %w[SCHEMA TRANSACTION].include?(payload[:name])

      queries << payload[:sql].squish
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      yield
    end

    queries
  end

  # Runs `change` once, straight after the first query matching `pattern` in
  # the block, to stand in for another request that gets in between.
  def after_query(pattern, change)
    pending = true
    callback = lambda do |_name, _started, _finished, _unique_id, payload|
      next unless pending && !payload[:cached] && payload[:sql].match?(pattern)

      pending = false
      change.call
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    assert_not pending, "no query matched #{pattern.inspect}"
  end
end
