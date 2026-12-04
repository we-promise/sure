# Islamweb's fatwas: the default until actual madhabs are added. Islamweb picks
# across schools (Imam Malik's view on debts, the majority's on combining
# wealth), so each ruling cites the fatwa it follows.
class Zakah::Madhabs::Islamweb
  # 2.5% of the whole net amount, not just the part above nisab.
  def rate = ruling(BigDecimal("0.025"), "en/470932")

  def nisab = ruling({ gold_grams: 85, silver_grams: 595, basis: :lower }, "en/470932")

  def combine_for_nisab
    ruling(%i[cash gold silver trade_goods], "en/401332", "en/81848", "ar/331138", "ar/484021", "ar/140040")
  end

  # Keyed by a line's ruling_key. The value says how the asset counts, so the
  # code valuing it reads the ruling instead of hard-coding it. Earned interest
  # isn't zakah: the user takes it out of a balance (see earned_interest).
  def assets
    {
      depository: ruling(:full_balance, "en/401332", "en/89755"),
      savings_gold: ruling(:pure_gold_weight, "en/401332"),
      trading: ruling(:market_value, "en/20049", "en/84386"),
      long_term_fixed: ruling(:cash_only, "en/142781"),
      mutual_fund: ruling(:market_value, "en/101614"),
      for_resale: ruling(:market_value, "en/344731"),
      not_for_resale: ruling(:exempt, "en/344731"),
      vehicle: ruling(:exempt, "en/87557"),
      worn_jewelry: ruling(:exempt, "en/516292"),
      # en/89106 makes jewelry worn only on special occasions zakatable,
      # against en/516292, so it is left for review.
      special_occasion_jewelry: ruling(:review, "en/89106"),
      pension: ruling(:review, "en/381421", "en/83679", "en/338818", "en/88934"),
      crypto: ruling(:review, "en/525448", "ar/441481")
    }
  end

  # Not zakah: all of it is given away. The page says so; there is no amount to enter.
  def earned_interest = ruling(:give_away, "en/89755")

  # Debt is set against surplus non-zakatable assets first, never against
  # personal need; due and deferred debts alike; interest owed isn't deducted.
  def debts
    ruling({ method: :surplus_first, deferred: :deducted, interest_owed: :not_deducted },
           "en/298531", "en/116828", "ar/119873", "ar/158371", "en/350707", "en/87557", "ar/137557")
  end

  # A Hijri year in the Umm al-Qura calendar; it breaks on any day below nisab;
  # gains join the running hawl. Zakah is checked on the anniversary itself,
  # not the day it is paid: once due it is a debt (ar/140241, ar/288091).
  #
  # missing_day is an app convention, not a fiqh ruling, so it cites no fatwa:
  # when the anniversary month has no day 30, the hawl ends on its last day.
  # That never delays the zakah, moves the date by one day at most, and the
  # user can always override the date.
  def hawl
    ruling({ calendar: :umm_al_qura, break_below_nisab: :any_day, gains: :join_hawl,
             missing_day: :last_day_of_month, anniversary_check: :on_anniversary },
           "en/49483", "en/151353", "ar/364963", "ar/140040", "ar/140241", "ar/288091")
  end

  private
    def ruling(value, *labels)
      Zakah::Ruling.new(value: value, sources: labels.map { |label| source(label) })
    end

    def source(label)
      language, id = label.split("/")
      Zakah::Source.new(label: label, url: "https://www.islamweb.net/#{language}/fatwa/#{id}/")
    end
end
