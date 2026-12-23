class BrexItem::Syncer < ProviderItem::Syncer
  private

    # Brex starts its next fetch from the last completed sync.
    def requires_complete_transactions?
      true
    end

    def credentials_error?(error)
      error.is_a?(Provider::Brex::BrexError) && error.error_type.in?([ :unauthorized, :access_forbidden ])
    end
end
