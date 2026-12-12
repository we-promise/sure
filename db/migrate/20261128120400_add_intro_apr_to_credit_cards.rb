# An introductory APR as one dated step: `apr` until `intro_apr_expires_on`,
# `after_intro_apr` from that date. Both nullable; the model requires them
# together.
class AddIntroAprToCreditCards < ActiveRecord::Migration[8.1]
  def change
    add_column :credit_cards, :intro_apr_expires_on, :date
    add_column :credit_cards, :after_intro_apr, :decimal, precision: 10, scale: 2
  end
end
