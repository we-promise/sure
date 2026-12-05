# Points the user to the app's mufti or an official fatwa body for a case the
# rules do not cover. `emphasis: true` is used when a question found no rule;
# `question` prefills the mufti form with it.
class Zakat::AskScholarComponent < ApplicationComponent
  attr_reader :emphasis, :question

  def initialize(emphasis: false, question: nil)
    @emphasis = emphasis
    @question = question
  end

  def mufti_path
    helpers.zakat_inquiries_path(q: question.presence)
  end

  def bodies
    Zakat::FatwaBodies.all
  end

  def message_key
    emphasis ? "zakat.ask_scholar.not_covered" : "zakat.ask_scholar.description"
  end
end
