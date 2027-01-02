class CryptosController < ApplicationController
  include AccountableResource
  include SimplefinAccountSettings

  permitted_accountable_attributes :id, :subtype, :tax_treatment
end
