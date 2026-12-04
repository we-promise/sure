class Demo::ZakatGenerator
  def initialize(savings, seed:)
    @savings = savings
    @seed = seed
  end

  # Example payments reported by the demo family. The calculator determines
  # the obligation separately. Only the savings entry changes the balance.
  def generate!
    family = @savings.family
    random = Random.new(@seed.to_i)
    last_due = Date.current - random.rand(30..90)
    previous_due = Zakat::LunarCalendar.hawl_start_for(last_due)
    installments = [ [ previous_due, 0 ], [ last_due, 0 ], [ last_due, random.rand(5..20) ] ]

    family.with_lock do
      category = family.categories.find_or_create_by!(name: "Zakat")
      installments.each_with_index.map do |(due_on, delay), index|
        paid_on = due_on + delay
        amount = random.rand(5_000..45_000).to_d / 100
        # Stable IDs let the same demo family reload its sample data without
        # adding another payment or claiming a user's own entry of the same amount.
        payment_id = Digest::UUID.uuid_v5(family.id, "demo-zakat-payment-#{index}")
        payment = family.zakat_payments.find_or_initialize_by(id: payment_id)
        payment.update!(paid_on: paid_on, hawl_due_date: due_on, amount: amount,
          currency: @savings.currency, note: "Sample Zakat payment")

        entry_id = Digest::UUID.uuid_v5(@savings.id, "demo-zakat-entry-#{index}")
        entry = @savings.entries.find_or_initialize_by(id: entry_id)
        entry.entryable ||= Transaction.new(category: category)
        entry.update!(date: paid_on, amount: amount, currency: @savings.currency, name: "Zakat payment")
        payment
      end
    end
  end
end
