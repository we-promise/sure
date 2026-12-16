namespace :purchases do
  desc "Re-check stored order reads against the current total rules and clear outdated mismatch flags (no AI calls)"
  task revalidate: :environment do
    cleared = Purchase.email.where("review_reasons @> ?", [ { reason: "items_mismatch" } ].to_json)
      .find_each.count(&:revalidate_items_total!)

    puts "cleared=#{cleared}"
  end

  desc "Read the shop's domain from stored order emails, for shop logos (no AI calls)"
  task backfill_domains: :environment do
    updated = Purchase.email.where(merchant_domain: nil).find_each.count(&:backfill_merchant_domain!)

    puts "updated=#{updated}"
  end
end
