# frozen_string_literal: true

class ProviderItem::AccountFlow
  module Setup
    def import_accounts_from_api
      raise NoApiTokenError unless item&.credentials_configured?

      available_accounts = fetch_accounts
      return nil if available_accounts.empty?

      existing_accounts = item.provider_accounts.index_by { |provider_account| provider_account.public_send(provider_account_class.external_id_column) }

      available_accounts.each do |account_data|
        account_id = account_data.with_indifferent_access[:id].to_s
        account_name = provider_account_class.name_for(account_data)
        next if account_id.blank? || account_name.blank?

        provider_account = existing_accounts[account_id]
        next if provider_account.present? && !provider_account_snapshot_changed?(provider_account, account_data)

        upsert_provider_account!(account_id, account_data)
      end

      nil
    end

    def unlinked_provider_accounts
      item.provider_accounts
          .left_joins(:account_provider)
          .where(account_providers: { id: nil })
    end

    def account_type_options
      supported_types = adapter_class.supported_account_types
      account_type_keys = {
        "depository" => "Depository",
        "credit_card" => "CreditCard",
        "investment" => "Investment",
        "crypto" => "Crypto",
        "loan" => "Loan",
        "other_asset" => "OtherAsset"
      }

      options = account_type_keys.filter_map do |key, type|
        next unless supported_types.include?(type)

        [ I18n.t("#{i18n_scope}.setup_accounts.account_types.#{key}"), type ]
      end

      [ [ I18n.t("#{i18n_scope}.setup_accounts.account_types.skip"), "skip" ] ] + options
    end

    def displayable_account_type_options
      account_type_options.reject { |_, type| type == "skip" }
    end

    def account_type_options_for(provider_account)
      account_type_options.select do |_, type|
        type == "skip" || provider_account_offered_as?(provider_account, type)
      end
    end

    def account_type_options_by_account(provider_accounts)
      provider_accounts.to_h { |provider_account| [ provider_account.id, account_type_options_for(provider_account) ] }
    end

    def subtype_options
      supported_types = adapter_class.supported_account_types
      all_subtype_options = {
        "Depository" => {
          label: I18n.t("#{i18n_scope}.setup_accounts.subtype_labels.depository"),
          options: translate_subtypes("depository", Depository::SUBTYPES)
        },
        "CreditCard" => {
          label: I18n.t("#{i18n_scope}.setup_accounts.subtype_labels.credit_card"),
          options: [],
          message: I18n.t("#{i18n_scope}.setup_accounts.subtype_messages.credit_card")
        },
        "Investment" => {
          label: I18n.t("#{i18n_scope}.setup_accounts.subtype_labels.investment"),
          options: translate_subtypes("investment", Investment::SUBTYPES)
        },
        "Loan" => {
          label: I18n.t("#{i18n_scope}.setup_accounts.subtype_labels.loan"),
          options: translate_subtypes("loan", Loan::SUBTYPES)
        },
        "OtherAsset" => {
          label: I18n.t("#{i18n_scope}.setup_accounts.subtype_labels.other_asset", default: "Other asset"),
          options: [],
          message: I18n.t("#{i18n_scope}.setup_accounts.subtype_messages.other_asset")
        }
      }

      if supported_types.include?("Crypto")
        all_subtype_options["Crypto"] = {
          label: I18n.t("#{i18n_scope}.setup_accounts.subtype_labels.crypto"),
          options: translate_subtypes("crypto", Crypto::SUBTYPES)
        }
      end

      all_subtype_options.slice(*supported_types)
    end

    def complete_setup!(account_types:, account_subtypes:, account_extras: {})
      created_accounts = []
      skipped_count = 0
      chosen_skip_count = 0
      valid_types = adapter_class.supported_account_types
      failed_count = 0

      submitted_provider_accounts = item.provider_accounts
                                        .where(id: account_types.keys)
                                        .includes(:account_provider)
                                        .index_by { |provider_account| provider_account.id.to_s }

      account_types.each do |provider_account_id, selected_type|
        # Only a skip the user chose is remembered; a blank or unsupported
        # type is skipped this time without being stored.
        # A skip counts only for one of this connection's unlinked accounts; a
        # stale one, for an account since linked or not on this connection, is ignored.
        if selected_type == "skip"
          skipped_account = submitted_provider_accounts[provider_account_id.to_s]
          next unless skipped_account && skipped_account.account_provider.blank?

          skipped_count += 1
          chosen_skip_count += 1
          begin
            remember_skipped_account(skipped_account)
          rescue StandardError => e
            # Still skipped this time; the account just awaits setup again.
            capture_setup_failure("Account skip could not be saved", e, provider_account_id: provider_account_id)
          end
          next
        end

        if selected_type.blank?
          skipped_count += 1
          next
        end

        provider_account = submitted_provider_accounts[provider_account_id.to_s]
        unless provider_account
          Rails.logger.warn("#{provider_name} account #{provider_account_id} not found for item #{item.id}")
          next
        end

        unless valid_types.include?(selected_type) && provider_account_offered_as?(provider_account, selected_type)
          Rails.logger.warn("Invalid account type '#{selected_type}' submitted for #{provider_name} account #{provider_account_id}")
          skipped_count += 1
          next
        end

        if provider_account.account_provider.present?
          Rails.logger.info("#{provider_name} account #{provider_account_id} already linked, skipping")
          next
        end

        selected_subtype = selected_subtype_for(
          selected_type: selected_type,
          submitted_subtype: account_subtypes[provider_account_id]
        )

        begin
          # Counted only once the transaction has committed: a COMMIT that fails
          # rolls the account back, and the rescue below counts it as failed.
          account = ActiveRecord::Base.transaction do
            attributes = provider_account.new_account_attributes(
              selected_type,
              {
                name: provider_account.name,
                balance: provider_account.balance_for(selected_type),
                currency: provider_account.currency.presence || family.currency,
                accountable_attributes: selected_subtype.present? ? { subtype: selected_subtype } : {}
              }
            )
            linked_account = Account.create_and_sync(attributes.merge(family: family, accountable_type: selected_type), skip_initial_sync: true, anchor_opening_balance: anchor_new_accounts?)

            AccountProvider.create!(account: linked_account, provider: provider_account)
            account_created(linked_account)
            extras = account_extras[provider_account_id.to_s]
            provider_account.update!(extras) if extras.present?
            linked_account
          end
          created_accounts << account
        rescue StandardError => e
          failed_count += 1
          Rails.logger.error("#{provider_name} account setup failed for #{provider_account_id}: #{e.class} - #{e.message}")
          Rails.logger.error(Array(e.backtrace).first(10).join("\n"))
          capture_setup_failure("Account setup failed", e, provider_account_id: provider_account_id)
        end
      end

      item.sync_later if created_accounts.any?

      SetupResult.new(created_accounts: created_accounts, skipped_count: skipped_count, chosen_skip_count: chosen_skip_count, failed_count: failed_count)
    end

    def import_accounts_with_user_facing_error
      import_accounts_from_api
    rescue NoApiTokenError
      I18n.t("#{i18n_scope}.setup_accounts.no_api_token")
    rescue provider_error_class => e
      Rails.logger.error("#{provider_name} API error: #{e.message}")
      capture_setup_failure("Inline account fetch failed", e)
      I18n.t("#{i18n_scope}.setup_accounts.api_error", message: provider_error_message(e))
    rescue StandardError => e
      Rails.logger.error("Unexpected error fetching #{provider_name} accounts: #{e.class}: #{e.message}")
      capture_setup_failure("Inline account fetch failed", e)
      I18n.t("#{i18n_scope}.setup_accounts.api_error", message: I18n.t("#{i18n_scope}.errors.unexpected_error"))
    end

    def complete_setup_result(account_types:, account_subtypes:, account_extras: {})
      result = complete_setup!(account_types: account_types, account_subtypes: account_subtypes, account_extras: account_extras)

      # Skipping every account is a completed setup too, when the user chose
      # the skips; blank or rejected types alone are not.
      completed = result.failed_count.zero? && (result.created_count.positive? || result.chosen_skip_count.positive?)
      SetupCompletion.new(success: completed, message: setup_notice(result))
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotSaved => e
      Rails.logger.error("#{provider_name} account setup failed: #{e.class} - #{e.message}")
      Rails.logger.error(Array(e.backtrace).first(10).join("\n"))
      capture_setup_failure("Account setup failed", e)
      SetupCompletion.new(
        success: false,
        message: I18n.t("#{i18n_scope}.complete_account_setup.creation_failed", error: e.message)
      )
    rescue StandardError => e
      Rails.logger.error("#{provider_name} account setup failed unexpectedly: #{e.class} - #{e.message}")
      Rails.logger.error(Array(e.backtrace).first(10).join("\n"))
      capture_setup_failure("Account setup failed", e)
      SetupCompletion.new(
        success: false,
        message: I18n.t(
          "#{i18n_scope}.complete_account_setup.creation_failed",
          error: I18n.t("#{i18n_scope}.complete_account_setup.unexpected_error")
        )
      )
    end

  private

    # Called for each unlinked account the user skips. A provider that
    # remembers the choice, so the account stops awaiting setup, overrides it.
    def remember_skipped_account(_provider_account)
    end

    def capture_setup_failure(message, error, **metadata)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "error",
        message: message,
        source: self.class.name,
        provider_key: provider_key,
        family: family,
        metadata: { "#{provider_key}_item_id": item&.id, error_class: error.class.name, error: error.message }.merge(metadata)
      )
    end

    def setup_notice(result)
      if result.failed_count.positive? && result.created_count.positive?
        I18n.t("#{i18n_scope}.complete_account_setup.partial_success", created_count: result.created_count, failed_count: result.failed_count)
      elsif result.skipped_count.positive? && result.created_count.positive?
        I18n.t("#{i18n_scope}.complete_account_setup.partial_skipped", created_count: result.created_count, skipped_count: result.skipped_count)
      elsif result.failed_count.positive?
        I18n.t("#{i18n_scope}.complete_account_setup.creation_failed_count", count: result.failed_count)
      elsif result.created_count.positive?
        I18n.t("#{i18n_scope}.complete_account_setup.success", count: result.created_count)
      elsif result.skipped_count.positive?
        I18n.t("#{i18n_scope}.complete_account_setup.all_skipped")
      else
        I18n.t("#{i18n_scope}.complete_account_setup.no_accounts")
      end
    end

    def translate_subtypes(type_key, subtypes_hash)
      subtypes_hash.map do |key, value|
        [
          I18n.t("#{i18n_scope}.setup_accounts.subtypes.#{type_key}.#{key}", default: subtype_label_default(type_key, key, value)),
          key
        ]
      end
    end

    # The label for a subtype the provider's locale doesn't name.
    def subtype_label_default(_type_key, key, value)
      value[:long] || key.to_s.humanize
    end

    def selected_subtype_for(selected_type:, submitted_subtype:)
      # A subtype of another account type is dropped, as if none was chosen.
      submitted_subtype = nil unless selected_type.constantize::SUBTYPES.key?(submitted_subtype.to_s)
      return CreditCard::DEFAULT_SUBTYPE if selected_type == "CreditCard" && submitted_subtype.blank?
      return Depository::DEFAULT_SUBTYPE if selected_type == "Depository" && submitted_subtype.blank?

      submitted_subtype
    end
  end
end
