# Ready-made demo households, one per edge case, so the Hanafi and Shafi'i
# answers can be compared live. Dates are relative to today; amounts are in
# shekels against a manual gold price, so nisab is 85 x 388.85 = 33,052.25.
# Each scenario gets its own family and admin user: scenarioN@zakat.local.
class Zakat::Scenarios
  PASSWORD = "Password1!"
  CURRENCY = "ILS"
  GOLD_PRICE = BigDecimal("388.85")

  Step = Data.define(:offset, :amount, :name)

  def self.definitions
    start = 368   # days ago: the year started more than one hawl ago
    mid = 186     # about half way through the year
    {
      1 => { title: "Dip below nisab mid-year", madhab_note: "Hanafi due 1,250; Shafi'i restarts the year",
             cash: [ Step.new(start, 50_000, "Salary savings"), Step.new(mid, -30_000, "Car repair"),
                     Step.new(mid - 14, 30_000, "Bonus") ] },
      2 => { title: "Wealth reaches zero", madhab_note: "Both restart the year",
             cash: [ Step.new(start, 50_000, "Savings"), Step.new(mid, -50_000, "Everything spent"),
                     Step.new(mid - 1, 50_000, "Refund") ] },
      3 => { title: "Growing wealth", madhab_note: "Hanafi 1,500; Shafi'i 1,000 due + 500 optional",
             cash: [ Step.new(start, 40_000, "Savings"), Step.new(mid, 20_000, "Inheritance") ] },
      4 => { title: "Gold price moves nisab", madhab_note: "Hanafi due 875; Shafi'i restarts",
             cash: [ Step.new(start, 35_000, "Savings") ],
             prices: [ [ mid, BigDecimal("420") ], [ mid - 14, GOLD_PRICE ] ] },
      5 => { title: "Debt pulls below nisab", madhab_note: "Hanafi no zakat; Shafi'i 1,250",
             cash: [ Step.new(start, 50_000, "Savings") ], card_debt: 25_000 },
      6 => { title: "Gregorian year", madhab_note: "Rate 2.577%, 365-day year",
             cash: [ Step.new(start, 40_000, "Savings"), Step.new(mid, 20_000, "Inheritance") ],
             profile: { calendar: "gregorian" } }
    }
  end

  def self.create_all!
    definitions.map { |number, definition| new(number, definition).create! }
  end

  MUFTI_EMAIL = "mufti@zakat.local"

  # A demo mufti in a family of their own, who answers questions sent with "Ask a mufti".
  def self.create_mufti!
    User.find_by(email: MUFTI_EMAIL)&.family&.destroy

    family = Family.create!(name: "Zakat mufti", currency: CURRENCY, locale: "ar",
                            country: "PS", timezone: "Asia/Hebron", date_format: "%d-%m-%Y")
    user = family.users.create!(email: MUFTI_EMAIL, first_name: "Mufti", last_name: "Demo", role: "admin",
                                password: PASSWORD, onboarded_at: Time.current)
    user.create_zakat_mufti!
    user
  end

  def initialize(number, definition)
    @number = number
    @definition = definition
  end

  def email = "scenario#{@number}@zakat.local"

  def create!
    User.find_by(email: email)&.family&.destroy

    family = Family.create!(name: "Zakat scenario #{@number}", currency: CURRENCY, locale: "en",
                            country: "PS", timezone: "Asia/Hebron", date_format: "%d-%m-%Y")
    user = family.users.create!(email: email, first_name: "Scenario", last_name: @number.to_s, role: "admin",
                                password: PASSWORD, onboarded_at: Time.current)
    user.create_zakat_profile!(@definition.fetch(:profile, {}))

    add_prices(family)
    add_cash(family, user)
    add_card(family, user) if @definition[:card_debt]

    { number: @number, email: email, title: @definition[:title], expected: @definition[:madhab_note] }
  end

  private
    def add_prices(family)
      Zakat::MetalPrice.create!(family: family, metal: "gold", date: Date.current - 400, price_per_gram: GOLD_PRICE,
                                currency: CURRENCY, source: "manual")
      Array(@definition[:prices]).each do |offset, price|
        Zakat::MetalPrice.create!(family: family, metal: "gold", date: Date.current - offset, price_per_gram: price,
                                  currency: CURRENCY, source: "manual")
      end
    end

    def add_cash(family, user)
      account = family.accounts.create!(name: "Savings", accountable: Depository.new(subtype: "savings"),
                                        balance: 0, currency: CURRENCY, owner: user)
      steps = @definition.fetch(:cash)
      Account::OpeningBalanceManager.new(account).set_opening_balance(balance: 0, date: Date.current - steps.first.offset - 1)

      # Sure stores income as a negative amount and spending as a positive one.
      steps.each do |step|
        account.entries.create!(entryable: Transaction.new, amount: -step.amount, name: step.name,
                                currency: CURRENCY, date: Date.current - step.offset)
      end
      materialize(account)
    end

    def add_card(family, user)
      card = family.accounts.create!(name: "Credit card", accountable: CreditCard.new, balance: 0,
                                     currency: CURRENCY, owner: user)
      Account::OpeningBalanceManager.new(card).set_opening_balance(balance: @definition[:card_debt],
                                                                    date: Date.current - 400)
      materialize(card)
    end

    def materialize(account)
      Balance::Materializer.new(account, strategy: :forward).materialize_balances
      account.reload
    end
end
