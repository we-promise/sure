# frozen_string_literal: true

module Api
  module V1
    class MerchantsController < BaseController
      # JSON bodies must name the `merchant` object explicitly: with wrapping,
      # every JSON request would look like a single-merchant create.
      wrap_parameters false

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
            @merchant.customized_by?(attributes) ? @merchant.convert_to_family_merchant_for(family, attributes) : @merchant
          else
            @merchant.update!(attributes)
            @merchant
          end

        render json: merchant_json(merchant)
      rescue ActiveRecord::RecordInvalid => e
        render_record_errors(e.record)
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

        target = merchants.find_by(id: params[:target_id])
        return render_not_found("Target merchant not found") unless target

        sources = merchants.where(id: Array(params[:source_ids])).where.not(id: target.id)
        if sources.empty?
          return render json: { error: "invalid_merchants", message: "Provide source_ids for at least one other merchant." },
                        status: :unprocessable_entity
        end

        merger = Merchant::Merger.new(family: family, target_merchant: target, source_merchants: sources)
        merger.merge!

        render json: { merged_count: merger.merged_count, merchant: merchant_json(target.reload) }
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
        # replace it with a random one.
        def merchant_attributes
          params.expect(merchant: [ :name, :color, :website_url ]).tap do |attributes|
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
