# Category, merchant and tag ids reach the transaction forms as raw ids. These
# lookups resolve them through the family, so a crafted request can't attach
# another family's records to a transaction. Each one returns nil (or drops the
# id) for anything the family can't use; callers decide whether that is a 404.
module Family::TransactionReferences
  extend ActiveSupport::Concern

  def transaction_category_id_for(id)
    return if id.blank?

    categories.where(id: id).pick(:id)
  end

  # The family's own merchants, plus the provider merchants the form's picker
  # offers (#available_merchants_for). Another family's merchant stays out even
  # when it already sits on a visible transaction, as in the API.
  def transaction_merchant_id_for(id, user:)
    return if id.blank?

    merchants.where(id: id).pick(:id) ||
      available_merchants_for(user).where(type: "ProviderMerchant", id: id).pick(:id)
  end

  def transaction_tag_ids_for(ids)
    tags.where(id: Array(ids).compact_blank).pluck(:id)
  end
end
