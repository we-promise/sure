# Measures ProviderMerchant::Enhancer's question: the website of a provider merchant, from its
# name alone. A sample answers right with the expected domain or an accepted alternative, or with
# null where null is expected or accepted; any other domain is a wrong website, the error that
# gives a merchant a wrong logo and merges it with unrelated merchants by website.
class Eval::Runners::MerchantEnhancementRunner < Eval::Runners::Base
  protected
    def feature = :enhance_merchants

    def process_samples
      all_samples = samples.to_a
      batch_size = Eval::GenerationClient.batch_size_for(provider, feature)
      log_progress("Processing #{all_samples.size} samples in batches of #{batch_size}")

      all_samples.each_slice(batch_size).with_index do |batch, batch_idx|
        log_progress("Processing batch #{batch_idx + 1}/#{(all_samples.size.to_f / batch_size).ceil}")
        process_batch(batch)
      end
    end

    def calculate_metrics
      Eval::Metrics::MerchantEnhancementMetrics.new(eval_run).calculate
    end

  private
    def process_batch(batch_samples)
      merchants = batch_samples.map { |sample| { id: sample.id, name: sample.merchant_name } }
      start_time = Time.current

      # Only an AI error from the model call is the batch's answer. Anything else (a cassette that
      # no longer matches, a bug, a failure while recording) fails the run with the real error
      # (Eval::Runners::Base#run) instead of scoring the batch as wrong.
      begin
        response = provider.enhance_provider_merchants(merchants: merchants, model: model)
      rescue Ai::Error::Base => e
        return record_batch_errors(batch_samples, e, latency_per_sample(start_time, batch_samples))
      end
      per_sample_latency = latency_per_sample(start_time, batch_samples)

      if response.success?
        record_batch_results(batch_samples, response.data, per_sample_latency)
      else
        record_batch_errors(batch_samples, response.error, per_sample_latency)
      end
    end

    def record_batch_results(batch_samples, enhancements, per_sample_latency)
      answers = enhancements.index_by { _1.merchant_id.to_s }
      # A sample the generation skipped has no answer: an error, not a null that could score as right.
      missing = batch_samples.reject { answers.key?(_1.id.to_s) }
      record_batch_errors(missing, no_answer_error(batch_samples, missing), per_sample_latency) if missing.any?

      (batch_samples - missing).each do |sample|
        raw_url = answers[sample.id.to_s].business_url
        actual_url = Eval::Sample.normalize_domain(raw_url)
        # Null as production reads it: any other answer is saved as the website, so one with no
        # domain in it ("https://") is a wrong website, not a null.
        null_returned = raw_url.blank? || raw_url.to_s.strip.casecmp?("null")
        correct = null_returned ? sample.null_accepted? : sample.acceptable_domains.include?(actual_url)

        record_result(
          sample: sample,
          # The answer as given too: ProviderMerchant::Enhancer stores it unnormalized and
          # deduplicates merchants by exact website.
          actual_output: { "business_url" => actual_url, "raw_business_url" => raw_url },
          correct: correct,
          exact_match: actual_url.present? && actual_url == sample.expected_domain,
          alternative_match: actual_url.present? && actual_url != sample.expected_domain && correct,
          null_expected: sample.expected_domain.nil?,
          null_returned: null_returned,
          latency_ms: per_sample_latency
        )
      end
    end

    def record_batch_errors(batch_samples, error, per_sample_latency)
      error_message = error.is_a?(Exception) ? error.message : error.to_s

      batch_samples.each do |sample|
        record_result(
          sample: sample,
          actual_output: { "error" => error_message },
          correct: false,
          null_expected: sample.expected_domain.nil?,
          null_returned: true,
          latency_ms: per_sample_latency,
          metadata: error_metadata(error)
        )
      end
    end

    def latency_per_sample(start_time, batch_samples)
      ((Time.current - start_time) * 1000).to_i / batch_samples.size
    end
end
