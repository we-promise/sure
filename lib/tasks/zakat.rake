# Zakat QA demo: a second, synthetic demo for checking the zakat feature by
# hand. It never touches the original Sure demo (config/demo.yml's user, its
# family or its seed data): it creates its own families and users, all marked
# with QA_TAG in their names and the example.test e-mail domain.
#
#   ZAKAT_QA_PASSWORD='choose-a-local-password' bin/rails zakat:qa_demo
#
# - Runs only when asked, and refuses to run in production.
# - Idempotent: re-running finds the same records by name and fixed dates, so
#   nothing is duplicated and amounts are not doubled.
# - Every price and date is fixed; nothing depends on today's market. Open the
#   pages with ?as_of=2026-12-01 to see the documented values (see
#   docs/zakat.md, "QA demo and expected values").
# - The password comes from ZAKAT_QA_PASSWORD; if it is not set a random one
#   is generated and printed once. No password is stored in the code.
namespace :zakat do
  # Live smoke test of the two price providers (network). Writes nothing; the
  # automated suite stubs these calls and never reaches the network.
  desc "Check the live gold/silver price providers (gold-api.com, Frankfurter) and print what they return"
  task prices_smoke: :environment do
    ok = true
    gold_api = Provider::GoldApi.new
    { "XAU" => "gold", "XAG" => "silver" }.each do |symbol, metal|
      response = gold_api.fetch_spot(symbol: symbol)
      if response.success?
        q = response.data
        per_gram = (q.price_per_ounce / Zakat::Profile::TROY_OUNCE_GRAMS).round(4)
        puts "gold-api    #{metal.ljust(6)} #{q.symbol} #{q.currency} #{q.price_per_ounce}/troy oz = #{per_gram}/g  updatedAt=#{q.updated_at&.iso8601} max-age=#{q.max_age.inspect}"
      else
        ok = false
        puts "gold-api    #{metal.ljust(6)} FAILED #{response.error&.failure_code}: #{response.error&.message}"
      end
    end

    frankfurter = Provider::Frankfurter.new
    { "XAU" => "gold", "XAG" => "silver" }.each do |symbol, metal|
      response = frankfurter.fetch_exchange_rates(from: symbol, to: "USD", start_date: Date.current - 7, end_date: Date.current)
      if response.success? && response.data.any?
        last = response.data.last
        puts "frankfurter #{metal.ljust(6)} #{response.data.size} days, #{last.date} #{symbol}->USD #{last.rate}/troy oz = #{(BigDecimal(last.rate.to_s) / Zakat::Profile::TROY_OUNCE_GRAMS).round(4)}/g"
      else
        ok = false
        puts "frankfurter #{metal.ljust(6)} FAILED #{response.error&.message || "no data"}"
      end
    end

    abort "zakat:prices_smoke FAILED" unless ok
    puts "zakat:prices_smoke OK"
  end

  desc "Create or refresh the isolated zakat QA demo (synthetic families and users). Uses ZAKAT_QA_PASSWORD or prints a generated one."
  task qa_demo: :environment do
    abort "zakat:qa_demo refuses to run in production." if Rails.env.production?

    password = ENV["ZAKAT_QA_PASSWORD"].presence || SecureRandom.base58(20)
    generated = ENV["ZAKAT_QA_PASSWORD"].blank?

    ZakatQaDemo.new(password: password, reset_password: !generated).run!

    puts "Zakat QA demo ready (as_of #{ZakatQaDemo::AS_OF})."
    ZakatQaDemo::USERS.each { |key, spec| puts "  #{key}: #{spec[:email]}" }
    puts(generated ? "  password for newly created users (generated, shown once): #{password}" : "  password: the value of ZAKAT_QA_PASSWORD")
    puts "  Sign in, then open /zakat?as_of=#{ZakatQaDemo::AS_OF}"
  end
end

# Defined in the rake file so it loads only for this task, never at app boot.
class ZakatQaDemo
  QA_TAG = "[Zakat QA]".freeze
  AS_OF = Date.new(2026, 12, 1)
  HISTORY_FROM = Date.new(2025, 6, 1) # more than one lunar year before AS_OF
  PRICES_FROM = Date.new(2024, 1, 1)  # fixed family prices every day from here to AS_OF
  GOLD_PER_GRAM = BigDecimal("100")   # synthetic: 85 g gold nisab = 8,500
  SILVER_PER_GRAM = BigDecimal("1")   # synthetic: 595 g silver nisab = 595

  USERS = {
    main: { email: "zakat-qa-main@example.test", first_name: "Qa", last_name: "Main", family: :a, madhab: "contemporary" },
    partner: { email: "zakat-qa-partner@example.test", first_name: "Qa", last_name: "Partner", family: :a, madhab: "maliki" },
    debtor: { email: "zakat-qa-debts@example.test", first_name: "Qa", last_name: "Debts", family: :b, madhab: "hanafi" },
    sharer: { email: "zakat-qa-shared@example.test", first_name: "Qa", last_name: "Shared", family: :b, madhab: "contemporary" }
  }.freeze

  FAMILIES = { a: "#{QA_TAG} Family A", b: "#{QA_TAG} Family B" }.freeze

  def initialize(password:, reset_password: false)
    @password = password
    @reset_password = reset_password
  end

  def run!
    ActiveRecord::Base.transaction do
      families = FAMILIES.transform_values { |name| family_named(name) }
      users = USERS.to_h { |key, spec| [ key, user_for(spec, families.fetch(spec[:family])) ] }
      families.each_value { |family| metal_prices!(family) }

      # 1. main (Contemporary): 10,000 cash since HISTORY_FROM, above the
      #    8,500 gold nisab for a full hawl; 100 recorded as paid.
      cash_account!(users[:main], "#{QA_TAG} Main savings", 10_000)
      payment!(users[:main], Date.new(2026, 6, 10), 100)

      # 2. partner (Maliki): 4,999.99 is below the 8,500 gold nisab.
      cash_account!(users[:partner], "#{QA_TAG} Partner savings", BigDecimal("4999.99"))

      # 3. debtor (Hanafi): 10,000 cash and a card owing 2,000.
      cash_account!(users[:debtor], "#{QA_TAG} Debts savings", 10_000)
      card_account!(users[:debtor], "#{QA_TAG} Debts card", 2_000)

      # 4. A 20,000 account owned by debtor and shared with sharer, who counts
      #    it in their finances. Each declares a 50% share.
      joint = cash_account!(users[:debtor], "#{QA_TAG} Joint savings", 20_000)
      AccountShare.find_or_create_by!(account: joint, user: users[:sharer]) do |share|
        share.permission = "read_only"
        share.include_in_finances = true
      end
      [ :sharer, :debtor ].each do |key|
        ZakatAccountSetting.find_or_initialize_by(user: users[key], account: joint).update!(ownership_percent: 50)
      end

      # 5. In-kind (main): a rain-fed wheat harvest and a grazing flock.
      ZakatHarvest.find_or_create_by!(user: users[:main], crop: "wheat", harvested_on: Date.new(2026, 9, 1)) do |harvest|
        harvest.quantity_kg = 1_000
        harvest.irrigation = "rain"
        harvest.note = QA_TAG
      end
      ZakatLivestockHerd.find_or_create_by!(user: users[:main], species: "sheep_goat", note: QA_TAG) do |herd|
        herd.head_count = 45
        herd.purpose = "grazing"
        herd.held_since = HISTORY_FROM
      end
    end
  end

  private
    attr_reader :password

    def family_named(name)
      Family.find_or_create_by!(name: name) do |family|
        family.currency = "USD"
        family.locale = "en"
        family.date_format = "%Y-%m-%d"
      end
    end

    def user_for(spec, family)
      user = User.find_or_initialize_by(email: spec[:email])
      if user.new_record?
        user.assign_attributes(family: family, first_name: spec[:first_name], last_name: spec[:last_name],
                               role: (family.users.exists? ? "member" : "admin"),
                               password: password, password_confirmation: password, onboarded_at: Time.current)
      elsif @reset_password
        user.password = password
        user.password_confirmation = password
      end
      user.preferences = (user.preferences || {}).merge("preview_features_enabled" => true)
      user.save!

      profile = ZakatProfile.find_or_initialize_by(user: user)
      profile.update!(madhab: spec[:madhab], madhab_source: "explicit", onboarded_at: profile.onboarded_at || Time.current)
      user
    end

    # One family price per day from PRICES_FROM to AS_OF. Each day takes the
    # latest price on or before it and a family price wins on its own date, so
    # live or reference provider prices can never change the QA results. The
    # upsert keeps re-runs from adding rows.
    def metal_prices!(family)
      now = Time.current
      rows = { "gold" => GOLD_PER_GRAM, "silver" => SILVER_PER_GRAM }.flat_map do |metal, price|
        (PRICES_FROM..AS_OF).map do |date|
          { family_id: family.id, metal: metal, currency: "USD", date: date, price_per_gram: price,
            source: ZakatMetalPrice::MANUAL_SOURCE, original_price: price, original_unit: "gram", purity: 1,
            fetched_at: now, created_at: now, updated_at: now }
        end
      end
      ZakatMetalPrice.upsert_all(rows, unique_by: :index_zakat_metal_prices_manual_unique,
                                       update_only: %i[price_per_gram source original_price original_unit purity])
    end

    def cash_account!(user, name, amount)
      manual_account!(user, name, amount, "Depository")
    end

    def card_account!(user, name, amount)
      manual_account!(user, name, amount, "CreditCard")
    end

    # A manual account opened on HISTORY_FROM with its whole balance and synced
    # inline, so its balance history exists before the task returns.
    def manual_account!(user, name, amount, type)
      existing = user.family.accounts.find_by(name: name)
      return existing if existing

      account = Account.create_and_sync(
        { family: user.family, owner: user, name: name, balance: amount, currency: "USD",
          accountable_type: type, accountable_attributes: {} },
        skip_initial_sync: true, opening_balance_date: HISTORY_FROM
      )
      account.syncs.create!.perform
      account.reload
    end

    def payment!(user, paid_on, amount)
      ZakatPayment.find_or_create_by!(user: user, paid_on: paid_on, currency: "USD", note: QA_TAG) do |payment|
        payment.amount = amount
        payment.recipient_category = "poor"
      end
    end
end
