require "digest"

module Zakat
  # Internal Rails entry point. Calendar, history and policy come from trusted adapters only.
  class AssessmentRunner
    class Profile < ApplicationRecord
      self.table_name = "zakat_profiles"
    end

    class Asset < ApplicationRecord
      self.table_name = "zakat_asset_profiles"
    end

    class Ownership < ApplicationRecord
      self.table_name = "zakat_ownerships"
    end

    class Version < ApplicationRecord
      self.table_name = "zakat_rule_versions"
    end

    class Policy < ApplicationRecord
      self.table_name = "zakat_nisab_policies"
    end

    class Nisab < ApplicationRecord
      self.table_name = "zakat_nisabs"
    end

    class Assessment < ApplicationRecord
      self.table_name = "zakat_assessments"
    end

    class Item < ApplicationRecord
      self.table_name = "zakat_assessment_items"
    end

    class Event < ApplicationRecord
      self.table_name = "zakat_audit_events"
    end

    def initialize(month_starts: [], aggregation_policy: nil, rules: Rules::Shafii.new)
      @months = month_starts
      @aggregation = aggregation_policy
      @rules = rules
    end

    def call(date:)
      user = Current.user
      raise ActiveRecord::RecordNotFound unless user && user == Current.true_user && user.family_id == Current.family&.id
      FoundationContract.date(date)
      Profile.transaction do
        profile = Profile.lock.find_by!(user_id: user.id, family_id: user.family_id)
        raise ArgumentError, "Unsupported profile" unless profile.madhhab == @rules.class::KEY &&
          CurrencyConverter::MINOR_UNITS.key?(profile.base_currency) && profile.country.present?

        assets = snapshot(user, profile, date)
        version, policy, record = approvals(profile, date)
        history = block_given? ? yield(profile.id, date, profile.base_currency) : {}
        days = review_transfers(user, profile, history.fetch(:history, []))
        crossing = history.fetch(:history_starts_at_crossing, false)
        calendar = OfficialHijriCalendar.new(country: profile.country, month_starts: @months)
        engine = Calculator.new(calendar: calendar, rules: @rules, aggregation_policy: @aggregation)
        result = engine.call(date: date, currency: profile.base_currency, assets: assets,
          threshold: record&.attributes&.symbolize_keys, history: days, history_starts_at_crossing: crossing)
        result[:reasons] |= [ "unapproved_rules" ] unless version
        result[:reasons] |= [ "missing_or_ambiguous_policy" ] unless policy
        result[:history] = days.map(&:to_h)
        result[:history_starts_at_crossing] = crossing
        result[:policy] = policy&.attributes
        result[:rule_digest] = version&.artifact_digest
        persist(profile, version, record, result)
      end
    end

    private
      def effective(scope, date)
        scope.where("effective_from <= ? AND (effective_to IS NULL OR effective_to > ?)", date, date)
      end

      def single(scope)
        rows = scope.limit(2).to_a
        rows.first if rows.one?
      end

      def approvals(profile, date)
        version = effective(Version.where(madhhab: profile.madhhab, status: "approved",
          version: @rules.class::VERSION), date).first
        return [] unless version && version.artifact_digest == @rules.class.artifact_digest
        policies = Policy.where(rule_version_id: version.id, policy_key: profile.preferred_policy_key,
          country: [ nil, profile.country ], status: "approved")
        policy = single(effective(policies, date))
        return [ version ] unless policy
        record = single(effective(Nisab.where(policy_id: policy.id, status: "verified"), date))
        valid = case policy.basis
        when "authority_published"
          record&.unit == "published_threshold" && policy.country == profile.country
        when "gold"
          record&.unit == "price_per_gram" && record.observed_on == date &&
            policy.fine_weight_grams == @rules.gold_nisab_grams
        end
        [ version, policy, valid && CurrencyConverter::MINOR_UNITS.key?(record.currency) ? record : nil ]
      end

      def snapshot(user, profile, date)
        accounts = user.accessible_accounts.where(family_id: profile.family_id).reorder(:id).to_a
        scope = { profile_id: profile.id, family_id: profile.family_id, account_id: accounts.map(&:id) }
        assets = effective(Asset.where(scope), date).index_by(&:account_id)
        shares = effective(Ownership.where(scope), date).index_by(&:account_id)
        balances = Balance.where(account_id: scope[:account_id], date: date).group_by { |b| [ b.account_id, b.currency ] }
        accounts.map do |account|
          asset = assets[account.id]
          share = shares[account.id]
          matches = balances.fetch([ account.id, account.currency ], [])
          unless asset&.evidence_status == "confirmed"
            next { id: account.id, problem: "unconfirmed_category" }
          end
          { id: account.id, kind: asset.kind, currency: account.currency,
            balance: matches.one? ? matches.first.end_balance : nil,
            fraction: share&.evidence_status == "confirmed" ? share.fraction : nil,
            permissible_personal_use: asset.details["permissible_personal_use"],
            evidence: { asset_id: asset.id, ownership_id: share&.id, balance_id: matches.one? ? matches.first.id : nil } }
        end
      end

      def review_transfers(user, profile, days)
        return days if days.empty? || days.any? { |day| !day.date.instance_of?(Date) }

        dates = days.map(&:date).minmax
        accounts = user.accessible_accounts.where(family_id: profile.family_id).reorder(nil)
        entries = Entry.where(account_id: accounts.select(:id), date: dates.first..dates.last,
          entryable_type: "Transaction").includes(:entryable).to_a
        ids = entries.map(&:entryable_id)
        pairs = Transfer.where(inflow_transaction_id: ids).or(Transfer.where(outflow_transaction_id: ids))
          .includes(inflow_transaction: :entry, outflow_transaction: :entry)
        links = Hash.new { |index, id| index[id] = [] }
        pairs.each do |transfer|
          links[transfer.inflow_transaction_id] << transfer
          links[transfer.outflow_transaction_id] << transfer
        end

        allowed_currencies = accounts.pluck(:id, :currency).to_h
        scope = { profile_id: profile.id, family_id: profile.family_id, account_id: allowed_currencies.keys,
          evidence_status: "confirmed" }
        assets = Asset.where(scope).where("effective_from <= ?", dates.last).group_by(&:account_id)
        shares = Ownership.where(scope).where("effective_from <= ?", dates.last).group_by(&:account_id)
        eligible_share = lambda do |entry|
          next unless allowed_currencies[entry.account_id] == entry.currency
          categories = dated_records(assets.fetch(entry.account_id, []), entry.date)
          ownership = dated_records(shares.fetch(entry.account_id, []), entry.date)
          next unless categories.one? && ownership.one?
          next unless %w[cash bank_account savings_account].include?(categories.first.kind)

          ownership.first.fraction
        end
        HawlTransferReview.new(entries: entries, transfers: links, eligible_share: eligible_share).annotate(days)
      end

      def dated_records(records, date)
        records.select { |record| record.effective_from <= date && (!record.effective_to || date < record.effective_to) }
      end

      def persist(profile, version, record, result)
        scope = Assessment.where(family_id: profile.family_id, profile_id: profile.id, assessment_date: result[:date])
        digest = Digest::SHA256.hexdigest(ActiveSupport::JSON.encode(result))
        key = { input_generation: profile.input_generation, input_digest: digest }
        previous = scope.order(revision: :desc).first
        return previous if previous && previous.input_digest == digest && previous.input_generation == profile.input_generation

        # A -> B -> A needs a fresh generation to preserve the revision chain.
        if scope.exists?(key)
          profile.update!(input_generation: profile.input_generation + 1)
          key[:input_generation] = profile.input_generation
        end
        row = scope.create!(**key, revision: previous ? previous.revision + 1 : 1, supersedes_id: previous&.id,
          rule_version_id: version&.id, nisab_id: record&.id, base_currency: profile.base_currency,
          status: result[:reasons].empty? ? "complete" : "incomplete", reason_codes: result[:reasons],
          nisab_amount: result[:nisab], zakatable_total: result[:zakatable_wealth],
          due_unrounded: result[:due_unrounded], due_amount: result[:zakat_due], evidence: result.except(:items))
        result[:items].each do |item|
          Item.create!(**item, family_id: profile.family_id, assessment_id: row.id, valuation_date: result[:date])
        end
        Event.create!(family_id: profile.family_id, profile_id: profile.id, actor_user_id: profile.user_id,
          event_type: "assessment_created", occurred_at: Time.current, metadata: { assessment_id: row.id })
        row
      end
  end
end
