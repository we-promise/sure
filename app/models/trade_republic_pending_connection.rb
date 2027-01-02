# A new Trade Republic connection while its first login is in progress. The
# connection itself (a TradeRepublicItem) is created only once Trade Republic
# approves the login. A cancelled login deletes the row; a lapsed one keeps it
# until it is cancelled, replaced by a new login, or removed by DataCleanerJob.
class TradeRepublicPendingConnection < ApplicationRecord
  include Encryptable, TradeRepublicLoginState

  # Like on TradeRepublicItem, the PIN is used for the login request only.
  attr_accessor :pin, :qr_login

  if encryption_ready?
    encrypts :phone_number
    encrypts :pending_login_state
  end

  belongs_to :family

  # The login starts before the record is saved, so the device ID is set in
  # Ruby rather than left to the database default; Trade Republic has to see
  # the same device from the first request on.
  attribute :device_id, :uuid, default: -> { SecureRandom.uuid }

  # A QR login needs no phone number; a phone number and PIN login does.
  validates :phone_number, presence: true, on: :create, unless: :qr_login

  # A login challenge lapses within minutes and every poll touches the row, so
  # a row left alone this long belongs to a login nobody finished. It still
  # holds the phone number and the login's cookies.
  STALE_AFTER = 1.day

  scope :stale, -> { where(updated_at: ...STALE_AFTER.ago) }

  def reload(*)
    super.tap { @pin = nil }
  end

  # The approval request lapsed (or never started). The row stays to show
  # that, and Add a connection is offered again; a new login replaces it.
  # Callers that already decoded the stage can pass it in.
  def lapsed?(stage = login_stage)
    pending_login_state.blank? || stage == "expired"
  end

  def trade_republic_provider(pin: self.pin)
    Provider::TradeRepublicClient.new(phone_number: phone_number, pin: pin, device_id: device_id)
  end

  # Creates the connection with the approved session. Trade Republic has seen
  # this login's device ID, so the connection keeps it.
  def connect!(session_blob:, brokerage_account_id:)
    transaction do
      item = family.trade_republic_items.create!(
        name: I18n.t("trade_republic_items.defaults.name"),
        currency: currency.presence || family.currency,
        phone_number: phone_number,
        device_id: device_id,
        session_blob: session_blob,
        brokerage_account_id: brokerage_account_id,
        status: :good
      )
      destroy!
      item
    end
  end
end
