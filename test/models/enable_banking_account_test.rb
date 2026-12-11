require "test_helper"

class EnableBankingAccountTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = EnableBankingItem.create!(
      family: @family,
      name: "Test EB",
      country_code: "FR",
      application_id: "app_id",
      client_certificate: "cert"
    )
    @account = EnableBankingAccount.create!(
      enable_banking_item: @item,
      name: "Mon compte",
      uid: "hash_abc123",
      currency: "EUR"
    )
  end

  # suggested_account_type / suggested_subtype mapping
  test "suggests Depository checking for CACC" do
    @account.update!(account_type: "CACC")
    assert_equal "Depository", @account.suggested_account_type
    assert_equal "checking", @account.suggested_subtype
  end

  test "suggests Depository savings for SVGS" do
    @account.update!(account_type: "SVGS")
    assert_equal "Depository", @account.suggested_account_type
    assert_equal "savings", @account.suggested_subtype
  end

  test "suggests CreditCard for CARD" do
    @account.update!(account_type: "CARD")
    assert_equal "CreditCard", @account.suggested_account_type
    assert_equal "credit_card", @account.suggested_subtype
  end

  test "suggests Loan for LOAN" do
    @account.update!(account_type: "LOAN")
    assert_equal "Loan", @account.suggested_account_type
    assert_nil @account.suggested_subtype
  end

  test "suggests Loan mortgage for MORT" do
    @account.update!(account_type: "MORT")
    assert_equal "Loan", @account.suggested_account_type
    assert_equal "mortgage", @account.suggested_subtype
  end

  test "returns nil for OTHR" do
    @account.update!(account_type: "OTHR")
    assert_nil @account.suggested_account_type
    assert_nil @account.suggested_subtype
  end

  test "suggests Depository savings for MOMA and ONDP" do
    @account.update!(account_type: "MOMA")
    assert_equal "Depository", @account.suggested_account_type
    assert_equal "savings", @account.suggested_subtype

    @account.update!(account_type: "ONDP")
    assert_equal "Depository", @account.suggested_account_type
    assert_equal "savings", @account.suggested_subtype
  end

  test "suggests Depository checking for NREX, TAXE, and TRAS" do
    @account.update!(account_type: "NREX")
    assert_equal "Depository", @account.suggested_account_type
    assert_equal "checking", @account.suggested_subtype

    @account.update!(account_type: "TAXE")
    assert_equal "Depository", @account.suggested_account_type
    assert_equal "checking", @account.suggested_subtype

    @account.update!(account_type: "TRAS")
    assert_equal "Depository", @account.suggested_account_type
    assert_equal "checking", @account.suggested_subtype
  end

  test "returns nil when account_type is blank" do
    @account.update!(account_type: nil)
    assert_nil @account.suggested_account_type
    assert_nil @account.suggested_subtype
  end

  test "is case insensitive for account type mapping" do
    @account.update!(account_type: "svgs")
    assert_equal "Depository", @account.suggested_account_type
    assert_equal "savings", @account.suggested_subtype
  end

  # upsert_enable_banking_snapshot! stores new fields
  test "stores product from snapshot" do
    @account.upsert_enable_banking_snapshot!({
      uid: "hash_abc123",
      identification_hash: "hash_abc123",
      currency: "EUR",
      cash_account_type: "SVGS",
      product: "Livret A"
    })
    assert_equal "Livret A", @account.reload.product
  end

  test "stores identification_hashes from snapshot" do
    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      identification_hashes: [ "hash_abc123", "hash_old456" ],
      currency: "EUR",
      cash_account_type: "CACC"
    })
    reloaded_account = @account.reload
    assert_includes reloaded_account.identification_hashes, "hash_abc123"
    assert_includes reloaded_account.identification_hashes, "hash_old456"
  end

  test "stores credit_limit from snapshot" do
    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "EUR",
      cash_account_type: "CARD",
      credit_limit: { amount: "2000.00", currency: "EUR" }
    })
    assert_equal 2000.00, @account.reload.credit_limit.to_f
  end

  test "stores account_servicer bic in institution_metadata" do
    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "EUR",
      cash_account_type: "CACC",
      account_servicer: { bic_fi: "BOURFRPPXXX", name: "Boursobank" }
    })
    metadata = @account.reload.institution_metadata
    assert_equal "BOURFRPPXXX", metadata["bic"]
    assert_equal "Boursobank", metadata["servicer_name"]
  end

  test "stores empty identification_hashes when not in snapshot" do
    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "EUR",
      cash_account_type: "CACC"
    })
    assert_equal [], @account.reload.identification_hashes
  end

  # Runs only with explicit encryption keys (see test/encryption_verification_test.rb).
  test "reads and syncs a legacy plaintext iban once encryption is on" do
    skip "Encryption not configured" unless EnableBankingAccount.encryption_ready?

    linked_account = accounts(:depository)
    AccountProvider.create!(provider: @account, account: linked_account)
    # A row written before the column was encrypted
    ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql([
      "UPDATE enable_banking_accounts SET iban = ? WHERE id = ?", "NL91ABNA0417164300", @account.id ])) # pipelock:ignore IBAN

    @account.reload
    assert_equal "NL91ABNA0417164300", @account.iban # pipelock:ignore IBAN

    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "EUR",
      cash_account_type: "CACC",
      iban: "NL91ABNA0417164300" # pipelock:ignore IBAN
    })

    assert_equal "NL91ABNA0417164300", linked_account.reload.account_identifier # pipelock:ignore IBAN
  end

  test "propagates iban to a blank linked account on sync" do
    linked_account = accounts(:depository)
    AccountProvider.create!(provider: @account, account: linked_account)

    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "EUR",
      cash_account_type: "CACC",
      iban: "NL91ABNA0417164300" # pipelock:ignore IBAN
    })

    assert_equal "NL91ABNA0417164300", linked_account.reload.account_identifier # pipelock:ignore IBAN
  end

  test "propagates a non-IBAN account number with its bank code and BIC" do
    linked_account = accounts(:depository)
    AccountProvider.create!(provider: @account, account: linked_account)

    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "GBP",
      cash_account_type: "CACC",
      account_id: { other: { identification: "3141 5926", scheme_name: "BBAN" } },
      account_servicer: { bic_fi: "BARCGB22", clearing_system_member_id: { clearing_system_id: "GBDSC", member_id: "20-00-00" } }
    })

    linked_account.reload
    assert_equal "31415926", linked_account.account_identifier
    assert_equal "BBAN", linked_account.account_identifier_scheme
    assert_equal "BARCGB22", linked_account.bank_bic
    assert_equal "GBDSC", linked_account.bank_clearing_system
    assert_equal "200000", linked_account.bank_clearing_member_id
  end

  test "keeps an account number whose bank code fails its check without the bank code" do
    linked_account = accounts(:depository)
    AccountProvider.create!(provider: @account, account: linked_account)

    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "GBP",
      cash_account_type: "CACC",
      account_id: { other: { identification: "12345", scheme_name: "BBAN" } },
      account_servicer: { clearing_system_member_id: { clearing_system_id: "GBDSC", member_id: "20-00-00" } }
    })

    linked_account.reload
    assert_equal [ "12345", "BBAN", nil, nil ],
      linked_account.values_at(:account_identifier, :account_identifier_scheme, :bank_clearing_system, :bank_clearing_member_id)
  end

  test "keeps a BBAN without a bank code as a BBAN" do
    linked_account = accounts(:depository)
    AccountProvider.create!(provider: @account, account: linked_account)

    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "GBP",
      cash_account_type: "CACC",
      account_id: { other: { identification: "12345678", scheme_name: "BBAN" } },
      account_servicer: { clearing_system_member_id: { clearing_system_id: "GBDSC" } }
    })

    assert_equal [ "12345678", "BBAN", nil ],
      linked_account.reload.values_at(:account_identifier, :account_identifier_scheme, :bank_clearing_system)
  end

  test "keeps the scheme code and issuer the bank sent" do
    linked_account = accounts(:depository)
    AccountProvider.create!(provider: @account, account: linked_account)

    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "USD",
      cash_account_type: "CACC",
      account_id: { other: { identification: "778899", scheme_name: "cuid", issuer: "CHIPS" } }
    })

    assert_equal [ "778899", "CUID", "CHIPS" ],
      linked_account.reload.values_at(:account_identifier, :account_identifier_scheme, :account_identifier_issuer)
  end

  test "does not store a masked identifier" do
    linked_account = accounts(:depository)
    AccountProvider.create!(provider: @account, account: linked_account)

    [
      { iban: "GB82 WEST **** **** 5432" },
      { other: { identification: "XXXXXXXXXXXX1234", scheme_name: "CPAN" } },
      { other: { identification: "4111111111111111", scheme_name: "CPAN" } }, # pipelock:ignore Credit Card Number
      { other: { identification: "411111", scheme_name: "MPAN" } },
      { other: { identification: "GB82WEST****5432", scheme_name: "MIBN" } },
      { other: { identification: "****5432", scheme_name: "BBAN" } }
    ].each do |account_id|
      @account.upsert_enable_banking_snapshot!({
        uid: "uid_uuid_123",
        identification_hash: "hash_abc123",
        currency: "GBP",
        cash_account_type: "CACC",
        account_id: account_id
      })

      assert_nil @account.bank_account_identification, account_id.inspect
      assert_nil linked_account.reload.account_identifier, account_id.inspect
    end
  end

  test "propagates the BIC along with the IBAN" do
    linked_account = accounts(:depository)
    AccountProvider.create!(provider: @account, account: linked_account)

    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "EUR",
      account_id: { iban: "NL91ABNA0417164300" }, # pipelock:ignore IBAN
      account_servicer: { bic_fi: "ABNANL2A" }
    })

    linked_account.reload
    assert_equal "IBAN", linked_account.account_identifier_scheme
    assert_equal "ABNANL2A", linked_account.bank_bic
    assert_nil linked_account.bank_clearing_member_id
  end

  test "normalizes iban by stripping dots, dashes, and other punctuation on sync" do
    @account.update!(iban: "nl91.abna-0417/1643:00'")

    assert_equal "NL91ABNA0417164300", @account.reload.iban # pipelock:ignore IBAN
  end

  test "propagates the iban without logging it in plaintext to data_enrichments" do
    linked_account = accounts(:depository)
    AccountProvider.create!(provider: @account, account: linked_account)

    assert_no_difference -> { DataEnrichment.where(enrichable: linked_account).count } do
      @account.upsert_enable_banking_snapshot!({
        uid: "uid_uuid_123",
        identification_hash: "hash_abc123",
        currency: "EUR",
        cash_account_type: "CACC",
        iban: "NL91ABNA0417164300" # pipelock:ignore IBAN
      })
    end

    assert_equal "NL91ABNA0417164300", linked_account.reload.account_identifier # pipelock:ignore IBAN
  end

  test "does not propagate an iban to a linked account type without one" do
    # Account#clear_unsupported_account_identification would drop the value on save anyway, so
    # the IBAN alone can't tell whether the sync skipped the vehicle. A family
    # account holding the same IBAN can: without the type check the sync runs
    # its conflict check for the vehicle and logs a bogus support warning.
    @family.accounts.create!(name: "Other account", balance: 0, currency: "USD", accountable: Depository.new, account_identifier: "NL91ABNA0417164300") # pipelock:ignore IBAN
    linked_account = accounts(:vehicle)
    AccountProvider.create!(provider: @account, account: linked_account)

    assert_no_difference [ "DebugLogEntry.count", -> { DataEnrichment.where(enrichable: linked_account).count } ] do
      @account.upsert_enable_banking_snapshot!({
        uid: "uid_uuid_123",
        identification_hash: "hash_abc123",
        currency: "USD",
        cash_account_type: "CACC",
        iban: "NL91ABNA0417164300" # pipelock:ignore IBAN
      })
    end

    assert_nil linked_account.reload.account_identifier
  end

  test "does not overwrite an already-present account iban on sync" do
    linked_account = accounts(:depository)
    linked_account.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN
    AccountProvider.create!(provider: @account, account: linked_account)

    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "EUR",
      cash_account_type: "CACC",
      iban: "NL91ABNA0417164300" # pipelock:ignore IBAN
    })

    assert_equal "AT611904300234573201", linked_account.reload.account_identifier # pipelock:ignore IBAN
  end

  test "does not resurrect an iban the user deliberately cleared" do
    linked_account = accounts(:depository)
    linked_account.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN
    linked_account.update!(account_identifier: nil) # simulates the account form clearing it, which locks the attribute
    linked_account.lock_saved_attributes!
    AccountProvider.create!(provider: @account, account: linked_account)

    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "EUR",
      cash_account_type: "CACC",
      iban: "NL91ABNA0417164300" # pipelock:ignore IBAN
    })

    assert_nil linked_account.reload.account_identifier
  end

  test "does not touch linked account when snapshot has no iban" do
    linked_account = accounts(:depository)
    AccountProvider.create!(provider: @account, account: linked_account)

    @account.upsert_enable_banking_snapshot!({
      uid: "uid_uuid_123",
      identification_hash: "hash_abc123",
      currency: "EUR",
      cash_account_type: "CACC"
    })

    assert_nil linked_account.reload.account_identifier
  end
  test "ignore! keeps the account's identity but drops what was fetched for it" do
    @account.update!(current_balance: 1234.56, raw_payload: { "uid" => "uid_1", "iban" => "FR7612345" },
      raw_transactions_payload: [ { "transaction_id" => "t1" } ])

    assert @account.ignore!

    @account.reload
    assert @account.ignored?
    assert_equal "hash_abc123", @account.uid
    assert_equal "Mon compte", @account.name
    assert_nil @account.current_balance
    assert_nil @account.raw_payload
    assert_nil @account.raw_transactions_payload
  end

  test "ignore! refuses an account that is linked to a Sure account" do
    @account.update!(current_balance: 10)
    AccountProvider.create!(account: accounts(:depository), provider: @account)

    assert_not @account.ignore!
    assert_not @account.reload.ignored?
    assert_equal 10, @account.current_balance
  end

  test "needs_setup leaves out linked and ignored accounts" do
    linked = EnableBankingAccount.create!(enable_banking_item: @item, name: "Linked", uid: "hash_linked", currency: "EUR")
    AccountProvider.create!(account: accounts(:depository), provider: linked)

    assert_equal [ @account ], @item.enable_banking_accounts.needs_setup.to_a

    @account.ignore!
    assert_empty @item.enable_banking_accounts.needs_setup
  end

  test "snapshot writers skip an account ignored after it was loaded" do
    stale = EnableBankingAccount.find(@account.id)
    @account.ignore!

    assert_no_changes -> { @account.reload.attributes } do
      assert_not stale.upsert_enable_banking_snapshot!(uid: "uid_1", identification_hash: "hash_abc123", name: "Renamed", currency: "EUR")
      assert_not stale.upsert_enable_banking_transactions_snapshot!([ { "transaction_id" => "t1" } ])
    end
  end

  test "relinking releases the identifier only from an account with the same identification" do
    family = families(:dylan_family)
    @account.stubs(:bank_account_identification).returns(account_identifier: "12345678", account_identifier_scheme: "CUID")
    other_scheme = family.accounts.create!(name: "Other scheme", balance: 0, currency: "EUR", accountable: Depository.new,
      account_identifier: "12345678", account_identifier_scheme: "OTHER")
    same_scheme = family.accounts.create!(name: "Same scheme", balance: 0, currency: "EUR", accountable: Depository.new,
      account_identifier: "12345678", account_identifier_scheme: "CUID")

    @account.release_account_identifier_from!(other_scheme)
    @account.release_account_identifier_from!(same_scheme)

    assert_equal "12345678", other_scheme.reload.account_identifier
    assert_nil same_scheme.reload.account_identifier
  end

  test "propagation follows a relink that committed after the account was loaded" do
    family = families(:dylan_family)
    former = family.accounts.create!(name: "Former", balance: 0, currency: "EUR", accountable: Depository.new)
    chosen = family.accounts.create!(name: "Chosen", balance: 0, currency: "EUR", accountable: Depository.new)
    provider_link = AccountProvider.create!(provider: @account, account: former)
    @account.stubs(:bank_account_identification).returns(account_identifier: "NL91ABNA0417164300", account_identifier_scheme: "IBAN") # pipelock:ignore IBAN

    # Loaded before the relink, as a sync that raced it would have.
    assert_equal former, @account.current_account
    provider_link.update!(account: chosen)

    @account.propagate_account_identifier_to_account!

    assert_nil former.reload.account_identifier
    assert_equal "NL91ABNA0417164300", chosen.reload.account_identifier # pipelock:ignore IBAN
  end
end
