# frozen_string_literal: true

module PlaidItemsHelper
  # A key set's option in the key picker. An admin may link with a member's
  # keys, which spends that member's Plaid Items, so the option says whose
  # keys they are.
  def plaid_credential_choice_label(plaid_credential)
    owner = plaid_credential.owner
    return plaid_credential.name if owner.blank? || plaid_credential.owned_by?(Current.user)

    t("plaid_items.choose_credential.credential_with_owner", name: plaid_credential.name, owner: owner.display_name)
  end
end
