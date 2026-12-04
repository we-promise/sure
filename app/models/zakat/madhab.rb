module Zakat::Madhab
  def self.for(name)
    case name.to_s
    when "hanafi" then Zakat::Madhab::Hanafi
    else Zakat::Madhab::Shafii
    end
  end
end
