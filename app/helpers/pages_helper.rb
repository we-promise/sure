module PagesHelper
  # The line under the dashboard greeting. Falls back to the generic subtitle
  # until there are accounts to talk about.
  def dashboard_headline(summary)
    return t("pages.dashboard.subtitle") unless summary

    safe_join([ net_worth_sentence(summary.net_worth_change), spending_sentence(summary.spending_change) ].compact, " ")
  end

  private
    def net_worth_sentence(change)
      return unless change
      return t("pages.dashboard.headline.net_worth_flat") if change.zero?

      t("pages.dashboard.headline.net_worth_#{change.positive? ? "up" : "down"}_html", amount: headline_amount(change))
    end

    def spending_sentence(change)
      return t("pages.dashboard.headline.spending_flat") if change.zero?

      t("pages.dashboard.headline.spending_#{change.positive? ? "up" : "down"}_html", amount: headline_amount(change))
    end

    def headline_amount(money)
      tag.span(money.abs.format(precision: 0), class: "font-medium text-primary privacy-sensitive")
    end
end
