class DepositoriesController <  ApplicationController
  include AccountableResource

  # Set here, not in the form, so a refused form keeps a blank choice.
  def new
    super
    @account.accountable.subtype = Depository::DEFAULT_SUBTYPE
  end
end
