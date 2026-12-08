# frozen_string_literal: true

# PluggyItem::AutoSetup — first-sync auto-account-creation.
#
# On the very first successful sync of a freshly-connected PluggyItem, this PORO
# creates a real Account (with an inferred accountable type) for every
# unlinked PluggyAccount and wires the polymorphic AccountProvider link — the
# same outcome the user would otherwise drive through the manual "Set up your
# Pluggy accounts" wizard (PluggyItemsController#complete_account_setup).
#
# Trigger (migration-free, evaluated by the Syncer's Phase 2.5 caller): the item
# has not completed initial setup yet (PluggyItem#has_completed_initial_setup? —
# i.e. no PluggyAccount is linked to an Account). Once anything is linked — by
# this PORO or by the user manually — every subsequent sync skips auto-setup, so
# new bank accounts the provider reports later fall through to the wizard for
# human review (the safer default for a finance app).
#
# Notes:
# - Reuses PluggyAccount#suggested_setup_account_type (the wizard's own type
#   detector) so auto-created accounts classify exactly the way the wizard
#   would, then maps the bucket string to an accountable class.
# - Uses pluggy_item.family (not Current.family) — this runs in a syncer/job
#   context with no controller auth.
# - Idempotent: skips any PluggyAccount that already has an AccountProvider.
# - Per-account rescue (warn-and-continue), so a single bad row cannot abort
#   the parent sync; the account it skipped waits for the setup wizard.
class PluggyItem::AutoSetup
  # Map the wizard-type buckets returned by PluggyAccount#suggested_setup_account_type
  # to the accountable class *names* Account#delegated_type accepts (mirrors the
  # ALLOWED_ACCOUNTABLE_TYPES cast PluggyItemsController#infer_accountable_type
  # performs). Stored as strings and constantized at call time — matching the
  # controller's lazy lookup — so requiring this file does not eager-load the
  # accountable classes at boot. Default fallback is Depository.
  ACCOUNTABLE_CLASS_NAMES = {
    "depository"  => "Depository",
    "credit_card" => "CreditCard",
    "loan"        => "Loan",
    "investment"  => "Investment",
    "other_asset" => "OtherAsset"
  }.freeze

  def initialize(pluggy_item)
    @pluggy_item = pluggy_item
  end

  def call
    set_up(pluggy_item.unlinked_pluggy_accounts)
  end

  # Money a connected bank account sets aside (a Mercado Pago "Cofrinho") is
  # savings in an account the user already chose to connect, so it is set up
  # on any sync, not only the first, as a savings account named after its
  # connection, which names the bank even when Pluggy reports none.
  def set_up_reserved_balances
    set_up(pluggy_item.unlinked_pluggy_accounts.reserved_balances)
  end

  private
    attr_reader :pluggy_item

    def set_up(pluggy_accounts)
      pluggy_accounts.each do |pluggy_account|
        create_account_for(pluggy_account)
      rescue => e
        Rails.logger.warn(
          "PluggyItem::AutoSetup - failed for pluggy_account #{pluggy_account.id} on item #{pluggy_item.id}: #{e.class} - #{e.message}"
        )
        DebugLogEntry.capture(
          category: "provider_sync_error",
          level: "warn",
          message: "Pluggy could not create an account for pluggy_account #{pluggy_account.id}; it waits for the setup wizard",
          source: self.class.name,
          provider_key: "pluggy",
          family: pluggy_item.family,
          metadata: { pluggy_item_id: pluggy_item.id, pluggy_account_id: pluggy_account.id, error_class: e.class.name, error: e.message }
        )
      end
    end

    def create_account_for(pluggy_account)
      return if pluggy_account.account_provider.present?

      reserved = pluggy_account.account_id.start_with?(PluggyAccount::RESERVED_ID_PREFIX)
      accountable_name = reserved ? "Depository" : ACCOUNTABLE_CLASS_NAMES.fetch(pluggy_account.suggested_setup_account_type, "Depository")
      family = pluggy_item.family

      # One transaction per account: a failed link rolls back its account, so
      # a later setup does not create a second one, and leaves the others.
      Account.transaction do
        # The sync runs without Current.user, so the owner comes from the
        # connection, not Account#assign_default_owner's first admin.
        account = family.accounts.create!(
          owner: pluggy_item.owner,
          name: reserved ? "#{pluggy_item.name} · #{pluggy_account.name}" : pluggy_account.name,
          balance: pluggy_account.balance_for(accountable_name),
          currency: pluggy_account.currency.presence || family.currency,
          accountable: if accountable_name == "Depository"
                         Depository.new(subtype: reserved ? "savings" : pluggy_account.suggested_depository_subtype)
                       else
                         accountable_name.constantize.new
                       end
        )
        account.auto_share_with_family! if family.share_all_by_default?
        pluggy_account.ensure_account_provider!(account)
      end
    end
end
