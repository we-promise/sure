# A user's allocation targets against the statement's actual mix: one row per
# class that is targeted or held, with the gap in points and in money, and
# whether the class sits inside the targets' band.
#
# Unclassified holdings have no class to compare, so they are left out of the
# base the weights are taken over and reported on their own (#unclassified).
# A position in a currency with no rate converts to nothing and drops out of
# the allocation, so while one is held there are no rows, and
# #missing_currencies names what is missing.
class Portfolio::Drift
  Row = Data.define(:bucket, :target, :actual, :gap_points, :gap_amount, :status)
  Unclassified = Data.define(:amount, :share)

  attr_reader :statement, :targets

  def initialize(statement, targets)
    @statement = statement
    @targets = targets
  end

  def missing_currencies
    @missing_currencies ||= statement.unconvertible_currencies
  end

  # Largest gap first. Targets that fail validation give none; with none set,
  # each held class is a row at a 0% target. Empty weights fail the sum check,
  # so with none set only an invalid band counts.
  def rows
    @rows ||= missing_currencies.any? || (targets.invalid? && (targets.set? || targets.errors.include?(:band))) ? [] : build_rows
  end

  # The unclassified amount and its share of the whole portfolio, or nil.
  def unclassified
    segment = segments.find { |s| s.id == InvestmentStatement::UNCLASSIFIED }
    Unclassified.new(amount: segment.amount, share: segment.weight) if segment
  end

  private
    def segments
      @segments ||= statement.allocation_by(targets.grouping)
    end

    # A targeted class with nothing held is not among the segments, so the
    # rows are the targeted classes and the held ones together.
    def build_rows
      held = segments.reject { |s| s.id == InvestmentStatement::UNCLASSIFIED }.to_h { |s| [ s.id, s.amount.amount ] }
      total = held.values.sum
      return [] unless total.positive?

      targeted = targets.weights.select { |_, weight| weight.positive? }
      (targeted.keys | held.keys)
        .map { |bucket| build_row(bucket, held.fetch(bucket, 0), targeted.fetch(bucket, 0), total) }
        .sort_by { |row| [ -row.gap_points.abs, row.bucket ] }
    end

    def build_row(bucket, amount, target, total)
      actual = amount / total * 100
      gap = actual - target

      Row.new(
        bucket: bucket,
        target: target,
        actual: actual.round(2),
        gap_points: gap.round(2),
        gap_amount: Money.new(amount - total * target / 100, statement.family.currency),
        status: status_for(gap)
      )
    end

    def status_for(gap)
      if gap.abs <= targets.band
        :in_band
      elsif gap.positive?
        :overweight
      else
        :underweight
      end
    end
end
