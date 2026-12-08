# The account's icon: an uploaded or picked logo, or else the provider's logo.
module Account::Logoable
  extend ActiveSupport::Concern

  LOGO_CONTENT_TYPES = %w[image/png image/jpeg image/gif image/webp image/vnd.microsoft.icon image/x-icon].freeze
  LOGO_MAX_SIZE = 1.megabyte

  included do
    has_one_attached :logo, dependent: :purge_later
    enum :logo_selection, { automatic: "automatic" }, default: :automatic, prefix: :logo
    # Only new uploads: logos stored before this check must not block saves.
    validate :logo_is_small_raster_image, if: -> { attachment_changes.key?("logo") && logo.attached? }
    # The account sidebar is cached by the accounts' updated_at, which an
    # attachment alone does not change.
    before_save { self.updated_at = Time.current if attachment_changes.key?("logo") }
    after_save { @institution_domain_saved = true if saved_change_to_institution_domain? }
    after_commit :purge_legacy_automatic_logo
    after_rollback { @institution_domain_saved = false }
  end

  def logo_url
    stored_logo_url || fallback_logo_url
  end

  # Names what #logo_url shows with a value that stays the same from one
  # render to the next. A stored logo's URL carries an expiry when
  # config.active_storage.urls_expire_in is set (as in production); that
  # expiry is rounded to the end of the day, so the URL stays the same through
  # the day and changes at the daily rollover, while its blob doesn't. The same image uploaded
  # again is a new blob, and the old one is purged, so the blob's id names it
  # rather than its checksum.
  #
  # Where stored URLs expire, the day is part of it too: a logo kept across
  # visits keeps the URL it was rendered with, so one that hasn't loaded yet
  # (in a closed group) must not be kept past its URL's expiry.
  def logo_identity
    if logo.attached? && logo.blob.persisted?
      [ "blob:#{logo.blob.id}", (Time.current.to_date if ActiveStorage.urls_expire_in) ].compact.join(":")
    else
      fallback_logo_url
    end
  end

  # What shows without a stored logo, and so what removing it brings back.
  def fallback_logo_url
    provider&.logo_url.presence
  end

  # A rejected upload re-rendered in the form is attached but unsaved and has no URL yet.
  #
  # With config.active_storage.urls_expire_in set, a blob URL carries its
  # expiry, to the millisecond by default, so each render made a new URL and
  # the browser fetched the logo again on every page, showing the initials
  # until it arrived. The expiry is rounded to the end of that day instead:
  # the URL stays the same all day, so the browser's cache serves it, and it
  # still expires no sooner than configured (at most a day later). It changes
  # on the same day boundary as #logo_identity.
  def stored_logo_url
    return unless logo.attached? && logo.blob.persisted?

    expiry = ActiveStorage.urls_expire_in && { expires_in: nil, expires_at: (Time.current + ActiveStorage.urls_expire_in).end_of_day }
    Rails.application.routes.url_helpers.rails_blob_path(logo, only_path: true, **expiry.to_h)
  end

  # Where the stored logo came from: a favicon service, "appstore",
  # "googleplay" or "rustore", or nil for an upload.
  def logo_source
    logo.blob.metadata["logo_source"] if logo.attached?
  end

  # The Account::LogoFetcher key of the stored logo, e.g. "appstore:123".
  def logo_key
    logo.blob.metadata["logo_key"] || logo_source if logo.attached?
  end

  # Whether the stored logo is the icon with `key` for the current domain,
  # and, given its `body`, still the same image. Favicon keys name only the
  # service, so the domain it was fetched for has to match too; icons stored
  # before that was recorded carry it in their filename ("tbank.ru.png").
  def stored_logo?(key, body: nil)
    return false unless logo.attached? && logo_key == key
    return false if body && logo.blob.checksum != Digest::MD5.base64digest(body)

    (logo.blob.metadata["logo_domain"] || logo.filename.base) == institution_domain
  end

  def logo_auto?
    logo.attached? && logo.blob.metadata["logo_auto"] == true
  end

  # Applies the icon chosen in the account form: an Account::LogoFetcher key,
  # "stored" to keep the stored logo, or "remove", which goes back to the
  # fallback icon. Returns false when the choice could not apply.
  def choose_logo(choice)
    case choice
    when "stored" then logo.attached? && update!(logo_selection: :automatic)
    when "remove"
      logo.purge if logo.attached?
      update!(logo_selection: :automatic, updated_at: Time.current)
    else Account::LogoFetcher.new(self).fetch(source: choice)
    end
  end

  # Sure only picks logos nobody chose: an empty slot or its own earlier pick.
  def logo_auto_fetchable?
    institution_domain.present? && logo_automatic? && (!logo.attached? || logo_auto?)
  end

  private
    def purge_legacy_automatic_logo
      domain_saved, @institution_domain_saved = @institution_domain_saved, false
      return unless domain_saved && institution_domain.blank? && logo_auto?

      logo.purge_later
      touch
    end

    # SVG is excluded: it can carry scripts and is not served inline anyway.
    def logo_is_small_raster_image
      unless logo.content_type.in?(LOGO_CONTENT_TYPES)
        errors.add(:logo, :invalid_content_type)
      end

      if logo.blob.byte_size > LOGO_MAX_SIZE
        errors.add(:logo, :too_large, max_size: LOGO_MAX_SIZE / 1.megabyte)
      end
    end
end
