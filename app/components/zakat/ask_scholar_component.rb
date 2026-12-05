# Points the user to an official fatwa body for a case the app's rules do not
# cover. `emphasis: true` is used when a question found no rule.
class Zakat::AskScholarComponent < ApplicationComponent
  attr_reader :emphasis

  def initialize(emphasis: false)
    @emphasis = emphasis
  end

  def bodies
    Zakat::FatwaBodies.all
  end

  def message_key
    emphasis ? "zakat.ask_scholar.not_covered" : "zakat.ask_scholar.description"
  end
end
