class Zakat::MadhabToggleComponent < ApplicationComponent
  attr_reader :result

  def initialize(result:)
    @result = result
  end

  def madhabs
    Zakat::Profile::MADHABS
  end

  def active?(madhab)
    result.madhab.to_s == madhab
  end
end
