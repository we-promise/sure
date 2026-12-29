# Ids of the accounts a user can open, which also knows whose they are: an
# account deleted since is still open to those who could open it then
# (Transfer::NamedAccount#readable_by?). A plain Set of ids works wherever
# this does, with no user.
class Account::AccessibleIds < Set
  attr_reader :user_id

  def initialize(ids = nil, user_id: nil)
    super(ids)
    @user_id = user_id
  end
end
