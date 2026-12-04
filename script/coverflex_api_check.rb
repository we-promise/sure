# frozen_string_literal: true

require "io/console"

def prompt_secret(label)
  print "#{label}: "
  value = STDIN.noecho(&:gets).to_s.chomp
  puts
  value
end

email = begin
  print "Coverflex email: "
  STDIN.gets.to_s.chomp
end
password = prompt_secret("Coverflex password")
provider = Provider::Coverflex.new

begin
  provider.login_access_token(email: email, password: password)
rescue Provider::Coverflex::OtpRequiredError
  otp = prompt_secret("SMS verification code")
  provider.login_access_token(email: email, password: password, otp: otp)
end

pockets = provider.get_pockets
meal_pockets = pockets.select { |pocket| pocket["type"].to_s.casecmp?("meal") }
results = meal_pockets.map do |pocket|
  movements = provider.get_movements(pocket_id: pocket.fetch("id"))
  {
    pocket_type: pocket["type"],
    currency: pocket.dig("balance", "currency"),
    balance_minor_units: pocket.dig("balance", "amount"),
    movement_count: movements.size,
    status_counts: movements.group_by { |movement| movement["status"].presence || "(missing)" }.transform_values(&:size),
    sample_movements: movements.first(3).map do |movement|
      {
        amount_minor_units: movement.dig("amount", "amount"),
        currency: movement.dig("amount", "currency"),
        is_debit: movement["is_debit"],
        type: movement["type"],
        status: movement["status"],
        executed_at: movement["executed_at"]
      }
    end
  }
end

puts JSON.pretty_generate(meal_pockets: results)
