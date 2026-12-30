# Precision over recall: a wrong website gives a merchant a wrong logo and merges it with
# unrelated merchants that share the website, while a null only leaves it without one. So beside
# accuracy this reports how many of the websites given were right, and counts a website given for
# a sample tagged must_be_null (a private person, say) as a hard failure that fails a CI run.
class Eval::Metrics::MerchantEnhancementMetrics < Eval::Metrics::Base
  MUST_BE_NULL_TAG = "must_be_null".freeze

  def calculate
    {
      accuracy: accuracy,
      precision: precision,
      recall: recall,
      null_accuracy: null_accuracy,
      wrong_websites: wrong_website_results.size,
      wrong_website_rate: rate(wrong_website_results.size, answered_results.size),
      not_bare_domain: not_bare_domain_results.size,
      hard_failures: hard_failures.size,
      hard_failure_samples: hard_failures.map { |r| r.sample.merchant_name },
      samples_processed: total_count,
      samples_correct: correct_count,
      samples_errored: error_count,
      error_rate: error_rate,
      avg_latency_ms: avg_latency_ms,
      total_cost: total_cost,
      cost_per_sample: cost_per_sample,
      by_difficulty: metrics_by_difficulty,
      by_tag: metrics_by_tag
    }
  end

  private
    def answered_results
      @answered_results ||= results.reject { |r| r.metadata&.key?("error") }
    end

    def website_results
      @website_results ||= answered_results.reject(&:null_returned)
    end

    def wrong_website_results
      @wrong_website_results ||= website_results.reject(&:correct)
    end

    # Of the websites the model gave, the share that were right; unknown when it gave none, so a
    # run whose every call failed doesn't look perfectly precise.
    def precision
      return nil if website_results.empty?

      rate(website_results.count(&:correct), website_results.size)
    end

    # Of the samples whose website is known and must be found, the share found.
    def recall
      findable = results.select { |r| r.sample.expected_domain.present? && !r.sample.null_accepted? }
      return 100.0 if findable.empty?

      rate(findable.count { |r| r.correct && !r.null_returned }, findable.size)
    end

    # Of the samples that expect null, the share answered null.
    def null_accuracy
      null_expected = results.select(&:null_expected)
      return 100.0 if null_expected.empty?

      rate(null_expected.count(&:correct), null_expected.size)
    end

    # Websites given in another form than a bare domain ("https://www.netflix.com/"). They score by
    # their domain, but production saves them as given, so they don't match the same website
    # saved by another merchant when merchants are deduplicated.
    def not_bare_domain_results
      website_results.reject { |r| r.actual_output["raw_business_url"] == r.actual_output["business_url"] }
    end

    def hard_failures
      @hard_failures ||= website_results.select { |r| r.sample.tags.include?(MUST_BE_NULL_TAG) }
    end

    def metrics_by_tag
      results.group_by { |r| r.sample.tags }.each_with_object(Hash.new { |h, k| h[k] = [] }) do |(tags, tag_results), by_tag|
        tags.each { |tag| by_tag[tag].concat(tag_results) }
      end.sort.to_h.transform_values do |tag_results|
        {
          count: tag_results.size,
          correct: tag_results.count(&:correct),
          accuracy: rate(tag_results.count(&:correct), tag_results.size),
          wrong_websites: tag_results.count { |r| !r.correct && !r.null_returned && !r.metadata&.key?("error") }
        }
      end
    end

    def rate(part, whole)
      return 0.0 if whole.zero?

      (part.to_f / whole * 100).round(2)
    end
end
