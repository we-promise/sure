# frozen_string_literal: true

# Read-only check of the Coverflex API assumptions behind Provider::Coverflex.
# Usage: bin/rails runner script/coverflex_api_check.rb
# Prompts for credentials (never stored or printed) and does not trust or save
# this device. Output is limited to shapes, counts, statuses and amounts.

require "io/console"
require "json"

$stdout.sync = true
$stderr.sync = true

def say(message)
  puts "[coverflex] #{message}"
end

def read_line(label, secret: false)
  visible_secret = secret && !$stdin.tty?
  say "(input is not a terminal; the next value will be visible)" if visible_secret
  print "#{label}: "
  value =
    if secret && !visible_secret
      $stdin.noecho(&:gets).tap { puts }
    else
      $stdin.gets
    end
  abort "[coverflex] No input received for #{label.downcase}; aborting." if value.nil?
  value.chomp.strip
end

def keys_of(value)
  value.is_a?(Hash) ? value.keys.sort : value.class.name
end

say "Read-only Coverflex API check against #{Provider::Coverflex::API_BASE_URL}"
say "Credentials are only kept in memory for this run."

email = read_line("Coverflex email")
abort "[coverflex] Email is required." if email.empty?
password = read_line("Coverflex password", secret: true)
abort "[coverflex] Password is required." if password.empty?

provider = Provider::Coverflex.new

begin
  say "Logging in..."
  begin
    provider.login_access_token(email: email, password: password)
    say "Logged in without an SMS code."
  rescue Provider::Coverflex::OtpRequiredError
    say "Coverflex sent an SMS code (login returned HTTP 202)."
    otp = read_line("SMS verification code", secret: true)
    abort "[coverflex] SMS code is required." if otp.empty?
    provider.login_access_token(email: email, password: password, otp: otp)
    say "Logged in with the SMS code."
  end

  say "Fetching pockets..."
  pockets = provider.get_pockets
  say "Found #{pockets.size} pocket(s) with types: #{pockets.map { |p| p["type"].inspect }.join(", ")}"
  say "Pocket keys: #{keys_of(pockets.first).inspect}" if pockets.any?

  meal_pockets = pockets.select { |pocket| CoverflexItem::Importer.meal_pocket?(pocket) }
  say "No meal pocket (types #{CoverflexItem::Importer::MEAL_POCKET_TYPES.inspect}) was found; the importer would import nothing." if meal_pockets.empty?

  results = meal_pockets.map do |pocket|
    say "Fetching movements for a meal pocket..."
    movements = provider.get_movements(pocket_id: pocket.fetch("id"))
    dates = movements.filter_map { |movement| movement["executed_at"].presence }.sort
    {
      balance: pocket["balance"].is_a?(Hash) ? pocket["balance"].slice("amount", "currency") : pocket["balance"],
      movement_count: movements.size,
      oldest_executed_at: dates.first,
      newest_executed_at: dates.last,
      movement_keys: keys_of(movements.first),
      status_counts: movements.group_by { |m| m["status"].presence || "(missing)" }.transform_values(&:size),
      type_counts: movements.group_by { |m| m["type"].presence || "(missing)" }.transform_values(&:size),
      is_debit_counts: movements.group_by { |m| m["is_debit"].inspect }.transform_values(&:size),
      sample_movements: movements.first(3).map do |m|
        {
          amount: m["amount"].is_a?(Hash) ? m["amount"].slice("amount", "currency") : m["amount"],
          is_debit: m["is_debit"],
          type: m["type"],
          status: m["status"],
          executed_at: m["executed_at"]
        }
      end
    }
  end

  puts JSON.pretty_generate(meal_pockets: results)

  # Looks for older history than /movements?pagination=no returns: the wrapper keys
  # reveal paging metadata, and /operations is the endpoint other clients use.
  history_summary = lambda do |path, params, list_key|
    data = JSON.parse(provider.send(:get, path, params: params).body.presence || "{}")
    wrapper = data[list_key]
    list = wrapper.is_a?(Hash) ? wrapper["list"] : wrapper
    list = [] unless list.is_a?(Array)
    dates = list.filter_map { |item| item["executed_at"].presence || item["inserted_at"].presence }.sort
    {
      top_level_keys: keys_of(data),
      wrapper_keys: keys_of(wrapper),
      wrapper_meta: wrapper.is_a?(Hash) ? wrapper.slice("current_page", "has_older", "results_per_page", "total_pages", "total_results") : nil,
      count: list.size,
      oldest: dates.first,
      newest: dates.last,
      item_keys: keys_of(list.first)
    }
  rescue Provider::Coverflex::Error, JSON::ParserError => e
    { error: "#{e.class.name.demodulize}: #{e.message}" }
  end

  if (pocket_id = meal_pockets.first&.fetch("id"))
    say "Checking how far back the history goes..."
    variants = {
      "movements default paging" => [ "/movements", { pocket_id: pocket_id }, "movements" ],
      "movements page 2" => [ "/movements", { pocket_id: pocket_id, page: 2 }, "movements" ],
      "movements per_page 500" => [ "/movements", { pocket_id: pocket_id, per_page: 500 }, "movements" ],
      "movements from 2020-01-01" => [ "/movements", { pocket_id: pocket_id, pagination: "no", "filters[movement_from]" => "2020-01-01" }, "movements" ],
      "movements last seven days" => [ "/movements", { pocket_id: pocket_id, pagination: "no", "filters[movement_from]" => 7.days.ago.to_date.iso8601 }, "movements" ],
      "movements without pocket" => [ "/movements", { pagination: "no" }, "movements" ],
      "operations" => [ "/operations", { pagination: "no" }, "operations" ]
    }
    history = variants.transform_values { |(path, params, key)| history_summary.call(path, params, key) }
    puts JSON.pretty_generate(history: history)
  end

  say "Done."
rescue Provider::Coverflex::Error => e
  abort "[coverflex] #{e.class.name.demodulize}: #{e.message}"
end
