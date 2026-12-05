class ZakatReview < ApplicationRecord
  belongs_to :user

  LEGACY_METHOD = "jo-shafii-1"
  CASH_METHOD = "jo-shafii-2"
  METHOD = "jo-shafii-3"
  ACCOUNT_TREATMENTS = {
    "Depository" => %w[cash rent].freeze,
    "Investment" => %w[cash].freeze,
    "Property" => %w[home rental trade].freeze
  }.freeze
  ASSET_TREATMENTS = {
    "Depository" => %w[cash rent restricted],
    "Investment" => %w[cash restricted],
    "Property" => %w[home rental trade disposed specialized],
    "Vehicle" => %w[personal operational rental trade disposed],
    "OtherAsset" => %w[personal operational rental trade disposed metal receivable specialized],
    "Crypto" => %w[specialized],
    "CreditCard" => %w[debt receivable],
    "Loan" => %w[debt],
    "OtherLiability" => %w[debt]
  }.freeze
  EXPANDED_SOURCES = {
    commerce: "https://aliftaa.jo/QuestionPrint.aspx?QuestionId=3712",
    trade_nisab: "https://aliftaa.jo/research-fatwas/2974",
    profits: "https://www.aliftaa.jo/fatwa/576/",
    shares: "https://www.aliftaa.jo/research-fatwas/663/"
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

  def expanded?
    method_version == METHOD
  end

  def account_ids
    ids = answers.fetch("accounts", {}).keys
    ids |= Array(answers["metal_lots"]).filter_map { |lot| lot["account_id"].presence } if expanded?
    ids
  end

  def authorized_accounts(viewer)
    raise ActiveRecord::RecordNotFound unless user_id == viewer.id
    accounts = viewer.accessible_accounts.historical.where(id: account_ids).order(:id).to_a
    raise ActiveRecord::RecordNotFound unless accounts.map(&:id).sort == account_ids.sort
    accounts
  end
end
