# frozen_string_literal: true

module Api
  module V1
    class MerchantsController < BaseController
      # JSON bodies must name the `merchant` object explicitly: with wrapping,
      # every JSON request would look like a single-merchant create.
      wrap_parameters false

      MERCHANT_FIELDS = %i[name color website_url].freeze

      before_action -> { authorize_scope!(:read) }, only: [ :index, :show, :logo ]
      before_action -> { authorize_scope!(:write) }, only: [ :create, :update, :destroy, :merge ]
      before_action :reject_guest_writes!, only: [ :create, :update, :destroy, :merge ]
      before_action :set_merchant, only: [ :update, :destroy ]

      def index
        family = current_resource_owner.family
        user = current_resource_owner

        @merchants = family.assignable_merchants_for(user).distinct.alphabetically.with_attached_logo

        render json: @merchants.map { |m| merchant_json(m) }
      rescue StandardError => e
        Rails.logger.error("API Merchants Error: #{e.message}")
        render json: { error: "Failed to fetch merchants" }, status: :internal_server_error
      end

      def show
        @merchant = accessible_merchant

        if @merchant
          render json: merchant_json(@merchant)
        else
          render json: { error: "Merchant not found" }, status: :not_found
        end
      rescue StandardError => e
        Rails.logger.error("API Merchant Show Error: #{e.message}")
        render json: { error: "Failed to fetch merchant" }, status: :internal_server_error
      end

      def logo
        merchant = accessible_merchant
        unless merchant&.logo&.attached? && FamilyMerchant::LOGO_CONTENT_TYPES.include?(merchant.logo.blob.content_type)
          return head :not_found
        end

        # Serve bytes through the adapter: storage redirects require browser auth.
        data = merchant.logo.variant(:small).processed.download
        expires_in 1.minute, public: false
        response.headers["Vary"] = "Authorization, X-Api-Key"
        response.headers["X-Content-Type-Options"] = "nosniff"
        send_data data, type: "image/webp", disposition: "inline", filename: "merchant-logo.webp"
      end

      # Creates one merchant from a JSON `merchant` object, or imports a CSV `file`.
      def create
        return create_merchant if params[:file].blank? && params.key?(:merchant)

        family = current_resource_owner.family

        unless params[:file].present?
          return render json: { error: "missing_file", message: "Please provide a merchant object or a CSV file." },
                        status: :unprocessable_entity
        end

        file = params[:file]

        if file.size > Import::MAX_CSV_SIZE
          return render json: {
            error: "file_too_large",
            message: "File is too large. Maximum size is #{Import::MAX_CSV_SIZE / 1.megabyte}MB."
          }, status: :unprocessable_entity
        end

        unless Import::ALLOWED_CSV_MIME_TYPES.include?(file.content_type)
          return render json: {
            error: "invalid_file_type",
            message: "Invalid file type. Please upload a CSV file."
          }, status: :unprocessable_entity
        end

        csv = Import.parse_csv_str(file.read)

        name_header = normalized_header(csv.headers, "name")
        unless name_header
          return render json: {
            error: "missing_column",
            message: "CSV must include a 'name' column."
          }, status: :unprocessable_entity
        end

        color_header = normalized_header(csv.headers, "color")
        website_url_header = normalized_header(csv.headers, "website_url", "website url", "website")

        imported = []
        skipped = []

        csv.each do |row|
          name = row[name_header].to_s.strip
          next if name.blank?

          merchant = family.merchants.find_or_initialize_by(name: name)

          if merchant.persisted?
            skipped << { name: name, reason: "already_exists" }
            next
          end

          merchant.color = row[color_header].to_s.strip.presence if color_header
          merchant.website_url = row[website_url_header].to_s.strip.presence if website_url_header

          if merchant.save
            imported << merchant
          else
            skipped << { name: name, errors: merchant.errors.full_messages }
          end
        end

        render json: {
          imported: imported.count,
          skipped: skipped.count,
          merchants: imported.map { |m| merchant_json(m) }
        }, status: :created
      rescue CSV::MalformedCSVError => e
        render json: { error: "invalid_csv", message: "CSV could not be parsed: #{e.message}" },
               status: :unprocessable_entity
      rescue StandardError => e
        Rails.logger.error("API Merchants Import Error: #{e.message}")
        render json: { error: "internal_server_error", message: "An unexpected error occurred" },
               status: :internal_server_error
      end

      # A family merchant is updated in place. A provider merchant is shared
      # across families, so a name or website change gives this family its own
      # copy (as the web UI does) and the response describes that copy.
      def update
        family = current_resource_owner.family
        attributes = merchant_attributes
        return render_invalid_color if invalid_color?(attributes)

        merchant =
          if @merchant.is_a?(ProviderMerchant)
            if @merchant.customized_by?(attributes)
              # The family's bills on this merchant move with its transactions.
              return unless require_access_to_merchant_records!([ @merchant ], series: true)

              @merchant.convert_to_family_merchant_for(family, attributes)
            else
              @merchant
            end
          else
            @merchant.update!(attributes)
            @merchant
          end

        render json: merchant_json(merchant)
      rescue ActiveRecord::RecordInvalid => e
        render_record_errors(e.record)
      rescue Merchant::RecurringSeriesConflictError => e
        render json: { error: "recurring_series_conflict", message: e.message }, status: :unprocessable_entity
      rescue ActiveRecord::RecordNotUnique => e
        render_unique_violation(e, "Update")
      rescue ActionController::ParameterMissing => e
        handle_bad_request(e)
      rescue StandardError => e
        Rails.logger.error("API Merchant Update Error: #{e.message}")
        render json: { error: "internal_server_error", message: "An unexpected error occurred" },
               status: :internal_server_error
      end

      # Deletes a family merchant. A provider merchant is shared across
      # families, so it is only unlinked from this family's transactions.
      def destroy
        # Deleting a family merchant also destroys its recurring series.
        return unless require_access_to_merchant_records!([ @merchant ], series: @merchant.is_a?(FamilyMerchant))

        if @merchant.is_a?(ProviderMerchant)
          @merchant.unlink_from_family(current_resource_owner.family)
        else
          @merchant.destroy!
        end

        head :no_content
      rescue StandardError => e
        Rails.logger.error("API Merchant Destroy Error: #{e.message}")
        render json: { error: "internal_server_error", message: "An unexpected error occurred" },
               status: :internal_server_error
      end

      # Moves the sources' transactions and rule references to the target.
      # Source family merchants are deleted; source provider merchants are kept
      # for other families.
      def merge
        family = current_resource_owner.family
        merchants = family.assignable_merchants_for(current_resource_owner)

        target_id, source_ids = merge_ids
        unless target_id
          return render_json({ error: "bad_request", message: "target_id must be one merchant id and source_ids a list of merchant ids" },
                             status: :bad_request)
        end

        target = merchants.find_by(id: target_id)
        return render_not_found("Target merchant not found") unless target

        sources = merchants.where(id: source_ids).where.not(id: target.id).to_a
        if sources.empty?
          return render json: { error: "invalid_merchants", message: "Provide source_ids for at least one other merchant." },
                        status: :unprocessable_entity
        end
        return unless require_access_to_merchant_records!(sources, series: true)

        merger = Merchant::Merger.new(family: family, target_merchant: target, source_merchants: sources)
        merger.merge!

        render json: { merged_count: merger.merged_count, merchant: merchant_json(target.reload) }
      rescue Merchant::RecurringSeriesConflictError => e
        render json: { error: "recurring_series_conflict", message: e.message }, status: :unprocessable_entity
      rescue Merchant::Merger::SplitRuleConflictError => e
        render json: { error: "split_rule_conflict", message: e.message }, status: :unprocessable_entity
      rescue StandardError => e
        Rails.logger.error("API Merchant Merge Error: #{e.message}")
        render json: { error: "internal_server_error", message: "An unexpected error occurred" },
               status: :internal_server_error
      end

      private

        def accessible_merchant
          family = current_resource_owner.family
          family.merchants.find_by(id: params[:id]) ||
            ProviderMerchant.joins(transactions: :entry)
              .where(entries: { account_id: family.accounts.accessible_by(current_resource_owner).select(:id) })
              .distinct.find_by(id: params[:id])
        end

        def create_merchant
          attributes = merchant_attributes
          return render_invalid_color if invalid_color?(attributes)

          merchant = current_resource_owner.family.merchants.new(attributes)

          if merchant.save
            render json: merchant_json(merchant), status: :created
          else
            render_record_errors(merchant)
          end
        rescue ActionController::ParameterMissing => e
          handle_bad_request(e)
        rescue ActiveRecord::RecordNotUnique => e
          render_unique_violation(e, "Create")
        rescue StandardError => e
          Rails.logger.error("API Merchant Create Error: #{e.message}")
          render json: { error: "internal_server_error", message: "An unexpected error occurred" },
                 status: :internal_server_error
        end

        # Writes act on the merchants `index` lists: the family's own plus
        # provider merchants on transactions in accounts the user can access.
        def set_merchant
          family = current_resource_owner.family
          @merchant = family.assignable_merchants_for(current_resource_owner).find_by(id: params[:id])
          render_not_found("Merchant not found") unless @merchant
        end

        # A blank color is treated as omitted: FamilyMerchant would otherwise
        # replace it with a random one. params.expect silently drops values of
        # the wrong type (e.g. a color array), so those are rejected first.
        def merchant_attributes
          raw = params[:merchant]
          if raw.is_a?(ActionController::Parameters) && MERCHANT_FIELDS.any? { |key| !raw[key].nil? && !raw[key].is_a?(String) }
            raise ActionController::ParameterMissing.new(:merchant)
          end

          params.expect(merchant: MERCHANT_FIELDS).tap do |attributes|
            attributes.delete(:color) if attributes.key?(:color) && attributes[:color].blank?
          end
        end

        # FamilyMerchant silently swaps an invalid color for a random one, which
        # suits CSV imports but would let an API client overwrite a chosen color.
        def invalid_color?(attributes)
          attributes.key?(:color) && !attributes[:color].to_s.match?(FamilyMerchant::COLOR_FORMAT)
        end

        def render_invalid_color
          render_validation_error("Color must be a hex color such as #4da568")
        end

        # target_id must be one id and source_ids a list of ids. Anything else
        # (an array target, nested objects) returns [nil, nil].
        def merge_ids
          target_id = params[:target_id]
          source_ids = params[:source_ids]
          return [ nil, nil ] unless target_id.is_a?(String) && source_ids.is_a?(Array) && source_ids.all?(String)
          # Rails drops nulls from JSON arrays, so check the body itself.
          return [ nil, nil ] unless raw_json_param("source_ids", source_ids).all?(String)

          [ target_id, source_ids ]
        end

        # Converting, unlinking, deleting and merging rewrite the family's
        # transactions for these merchants in every account that uses them, not
        # just the ones the caller can see. A merchant change on a transaction
        # needs the annotate tier, as in the transactions API. With series: true
        # (deleting a family merchant, merging) the merchants' recurring series
        # change too, which needs the write tier, as editing a bill does.
        def require_access_to_merchant_records!(merchants, series: false)
          family = current_resource_owner.family
          user = current_resource_owner
          ids = merchants.map(&:id)

          transaction_account_ids = Entry.where(entryable_type: "Transaction", entryable_id: family.transactions.where(merchant_id: ids).select(:id))
            .distinct.pluck(:account_id)
          blocked = transaction_account_ids - family.accounts.annotatable_by(user).where(id: transaction_account_ids).pluck(:id)

          if series
            series_account_ids = family.recurring_transactions.where(merchant_id: ids)
              .pluck(:account_id, :destination_account_id).flatten.compact.uniq
            blocked |= series_account_ids - family.accounts.writable_by(user).where(id: series_account_ids).pluck(:id)
          end
          return true if blocked.empty?

          render_json({ error: "forbidden", message: "This merchant is used in accounts you can't change" }, status: :forbidden)
          false
        end

        # Only the family/name index means a duplicate name (a concurrent create
        # or rename won the race); anything else is unexpected.
        def render_unique_violation(error, context)
          return render_validation_error("Name has already been taken") if error.message.include?("index_merchants_on_family_id_and_name")

          Rails.logger.error("API Merchant #{context} Error: #{error.message}")
          render json: { error: "internal_server_error", message: "An unexpected error occurred" }, status: :internal_server_error
        end

        # The value as sent in a JSON body, before Rails' parameter munging (the
        # body already parsed once, for params); the parsed parameter otherwise.
        def raw_json_param(key, parsed)
          return parsed unless request.media_type == "application/json"

          body = JSON.parse(request.raw_post)
          body.is_a?(Hash) && body.key?(key) ? body[key] : parsed
        end

        def render_not_found(message)
          render json: { error: "not_found", message: message }, status: :not_found
        end

        def render_record_errors(record)
          render_validation_error(record.errors.full_messages.to_sentence, record.errors.full_messages)
        end

        def merchant_json(merchant)
          {
            id: merchant.id,
            name: merchant.name,
            logo_url: helpers.api_merchant_logo_url(merchant),
            type: merchant.type,
            color: merchant.color,
            website_url: merchant.website_url,
            created_at: merchant.created_at,
            updated_at: merchant.updated_at
          }
        end

        def normalized_header(headers, *candidates)
          normalized_map = headers.to_h { |h| [ normalize(h), h ] }
          candidates.each do |candidate|
            header = normalized_map[normalize(candidate)]
            return header if header.present?
          end
          nil
        end

        def normalize(str)
          str.to_s.strip.downcase.gsub(/\*/, "").gsub(/[\s_-]+/, "_")
        end
    end
  end
end
