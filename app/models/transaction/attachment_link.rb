# A receipt or invoice kept in another system, such as a document archive.
# Sure stores the address only and never requests it.
class Transaction::AttachmentLink < ApplicationRecord
  # Applies to adding a link. Merging, importing and changing a split keep every
  # link a transaction already had, even when that makes more than this.
  MAX_PER_TRANSACTION = 10
  MAX_URL_LENGTH = 2048
  MAX_TITLE_LENGTH = 255

  LimitReached = Class.new(StandardError)

  # Active Record already defines #transaction. Touching keeps caches keyed on
  # the entry fresh, as attaching a file does.
  belongs_to :linked_transaction, class_name: "Transaction", foreign_key: :transaction_id, touch: true

  normalizes :url, with: ->(url) { url.strip }
  normalizes :title, with: ->(title) { title.strip.presence }

  validates :url, presence: true, length: { maximum: MAX_URL_LENGTH }
  # PostgreSQL cannot store a NUL character.
  validates :title, length: { maximum: MAX_TITLE_LENGTH }, format: { without: /\0/ }
  validate :url_is_http, if: -> { url.present? }

  def host
    URI.parse(url).host
  end

  def label
    title || url
  end

  private
    # The address becomes an href, so any other scheme (javascript:, data:) is refused.
    def url_is_http
      uri = URI.parse(url)
      errors.add(:url, :invalid_link) unless uri.is_a?(URI::HTTP) && uri.host.present?
    rescue URI::Error
      errors.add(:url, :invalid_link)
    end
end
