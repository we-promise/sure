# Zakat al-Fitr's overview. Its pages are not built yet, so the current
# season shows a placeholder, behind the same gates as Zakat al-Mal.
class Fitr::SeasonsController < ApplicationController
  include ZakahFeatureGuardable

  def current
  end
end
