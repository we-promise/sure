class ZakatReview < ApplicationRecord
  belongs_to :user

  LEGACY_METHOD = "jo-shafii-1"
  METHOD = "jo-shafii-2"
  ACCOUNT_TREATMENTS = {
    "Depository" => %w[cash rent].freeze,
    "Investment" => %w[cash].freeze,
    "Property" => %w[home rental trade].freeze
  }.freeze
  SOURCES = {
    cash: "https://aliftaa.jo/fatwa/3092/",
    gold: "https://aliftaa.jo/fatwa/4327/",
    silver: "https://www.aliftaa.jo/photos/3fee077a-9e60-4e3c-8db9-c4e83032b564.pdf#page=49",
    jewelry: "https://aliftaa.jo/fatwa/2280/",
    rental: "https://aliftaa.jo/fatwa/1217/",
    trade: "https://aliftaa.jo/fatwa/2975/",
    debt: "https://aliftaa.jo/fatwa/255/"
  }.freeze

  validates :assessment_date, :currency, :method_version, presence: true
  validate { errors.add(:assessment_date, :invalid) if assessment_date && assessment_date.future? }

  def account_ids
    answers.fetch("accounts", {}).keys
  end

  def authorized_accounts(viewer)
    raise ActiveRecord::RecordNotFound unless user_id == viewer.id
    accounts = viewer.accessible_accounts.historical.where(id: account_ids).order(:id).to_a
    raise ActiveRecord::RecordNotFound unless accounts.map(&:id).sort == account_ids.sort
    accounts
  end
end
